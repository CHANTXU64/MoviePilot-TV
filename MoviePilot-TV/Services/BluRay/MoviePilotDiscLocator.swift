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

  private func context(profile: String, edition: String) -> Data {
    var fields = [profile, key.server, key.type, key.item, key.source, key.instance ?? "", key.owner ?? "",
      location.base64EncodedString(), fingerprint.base64EncodedString(), edition, originalMapping?.base64EncodedString() ?? "", nfo?.rawValue ?? ""]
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
  private(set) var searchLibrary = false
  private(set) var movieRoots = Set<DiscPath>()
  private(set) var inventory: DiscInventory?
  private(set) var queued: QueuedEpisode?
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
    guard !version.sources.isEmpty, item.kind != .episode || version.source.isBluRayFolder else { return DiscEdition(nil) }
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
          status.hasKnownUser, let binding = scope.latestBinding(for: connection.serverName),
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

  /// 先从本人的连接复核单集和整剧，再选用可用的读盘账号。
  static func episodeDisc(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, queued: QueuedEpisode?, host: DiscPicker.Host, fromQueue: Bool, searchLibrary: Bool = false,
    inventory: DiscInventory? = nil, manualTitle: Bool = false) async throws -> BluRayDisc? {
    guard let (target, owner) = try await episodeTarget(version, connection: connection, scope: scope, queued: queued,
      host: host, fromQueue: fromQueue, searchLibrary: searchLibrary, manualTitle: manualTitle) else { return nil }
    target.inventory = inventory
    if !fromQueue, inventory?.asksAgain == true || manualTitle {
      target.episodeSelector?.asksAgain = true
    }
    return try await target.locate(using: owner)
  }

  /// 单集面板里的查找。只列出这一集能用的盘，选了再按「播放」才打开。
  static func searchEpisode(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, queued: QueuedEpisode) async throws -> EpisodeDiscs {
    guard let (target, owner) = try await episodeTarget(version, connection: connection, scope: scope, queued: queued,
      host: .player, fromQueue: false, searchLibrary: true) else { throw DiscError.missing }
    return try await owner.readingDiscs(retry: true) { api in
      let access = DiscAccess(api: api, owner: owner, target: target, proxy: api === owner ? nil : owner.adminSessionProxy,
        settings: api.verifiedDiscSettings, verify: {})
      return try await target.listEpisodeDiscs(using: access, api: api)
    }
  }

  private static func episodeTarget(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, queued: QueuedEpisode?, host: DiscPicker.Host, fromQueue: Bool,
    searchLibrary: Bool, manualTitle: Bool = false) async throws -> (target: VerifiedPlaybackTarget, owner: APIService)? {
    let original = version.item
    guard original.kind == .episode, !version.isExtra, version.source.isBluRayFolder || searchLibrary,
      queued?.isManualOnly != true, let owner = scope.apiService, owner.canOfferDiscSearch else { return nil }
    try connection.validateForReading()
    let item = try await freshEpisode(original, connection: connection)
    try scope.check()
    let series = await PlaybackMetadataLookup.seriesItem(for: item, on: connection, scope: scope)
    try scope.check()
    let ids = series?.externalIDs ?? [:]
    let verifiedCopy = series.flatMap { queued?.context.verifiesCopy($0) }
    guard verifiedCopy != false else { throw DiscError.changed }
    guard let position = DiscEpisodeSelector.server(item,
      name: version.source.isBluRayFolder ? version.source.name : nil, path: version.episodeDiscPath,
      queued: queued, fromQueue: fromQueue) else { return nil }
    let work = series.flatMap { DiscWork(series: $0, season: position.list.season, group: position.list.episodeGroup) }
    // 只有已核实的同剧副本才能用详情页编号排除错盘。补充编号不参与认领原盘或授权代读。
    let expected = verifiedCopy == true ? queued?.context.expected : nil
    let additional = expected?.externalIDs.filter { work?.ids[$0.key] == nil } ?? [:]
    let target = Self(scope: scope, connection: connection, version: version, item: item, ids: ids,
      additionalIDs: additional, explicit: searchLibrary, pickerHost: host, memoryKey: nil,
      offersOriginal: !searchLibrary && !manualTitle)
    try await target.verifySelection(on: item)
    target.work = work
    target.queued = queued
    target.episodeSelector = position.selector
    target.searchLibrary = searchLibrary
    return (target, owner)
  }

  private func locate(using owner: APIService) async throws -> BluRayDisc {
    // 本机有同服管理员登录时一律用管理员的权限、路径映射和整理记录。没有才用本人的读盘权限。
    if let proxy = owner.adminSessionProxy, proxy.availability != .absent {
      do { return try await proxy.prepareBluRayPlayback(for: self) }
      catch let miss as DiscLookupMiss where !proxy.isReady && owner.canReadLocalDisc {
        Logger.info("[Playback] 本机管理员登录不可用，改用本人权限读盘：\(miss.reason)")
      }
    }
    guard owner.canReadLocalDisc else { throw DiscLookupMiss(reason: .unavailable) }
    return try await MoviePilotDiscLocator.prepare(self, using: owner)
  }

  /// 媒体库给这一集标的盘目录。`certain` 表示唯一且没有违背手动映射，可以不问直接用。
  private func directDiscs(using access: DiscAccess) async throws -> (loaders: [MoviePilotDiscDirectoryLoader], certain: Bool) {
    guard let path = version.episodeDiscPath else { return ([], false) }
    let mapped = try access.settings.mapped(path, server: connection.serverName)
    let libraries = try await access.mountLibraries()
    let pinned = access.settings.hasMapping(for: path, server: connection.serverName)
    let paths = [mapped] + (pinned ? [path] : []) + path.remapped(under: libraries).filter { $0 != mapped }
    var valid = [MoviePilotDiscDirectoryLoader]()
    for root in paths where root == mapped || work != nil {
      if let loader = try? await access.episodeLoader(at: root, target: self, in: libraries, selected: root == mapped) {
        valid.append(loader)
        if root == mapped { break }
      }
      try scope.check()
      try connection.validateForReading()
    }
    return (valid, valid.count == 1 && (!pinned || valid[0].root == mapped))
  }

  private func matching(_ inventory: DiscInventory, number: Int) -> [DiscInventory.Entry] {
    inventory.candidates(number: number).filter { !edition.conflicts(with: DiscEdition($0.root.editionLabel)) }
  }

  fileprivate func listEpisodeDiscs(using access: DiscAccess, api: APIService) async throws -> EpisodeDiscs {
    guard let selector = episodeSelector else { throw DiscError.missing }
    let direct = try await directDiscs(using: access)
    let linked = direct.loaders.map { DiscInventory.Entry(root: $0.root, range: selector.range, verified: direct.certain) }
    let roots = Set(linked.map(\.root))
    guard let work else {
      guard !linked.isEmpty else { throw DiscError.missing }
      return EpisodeDiscs(work: nil, entries: linked, partial: false, season: nil, directRoots: roots)
    }
    // 仅主动查找补查其他盘。自动起播仍可直接用媒体库指向的目录。
    let found: DiscInventory
    do {
      found = try await MoviePilotDiscLocator.inventory(work, target: self, access: access, api: api, search: true)
    } catch {
      try scope.check()
      try connection.validateForReading()
      try await access.checkAuthorization()
      guard !linked.isEmpty, !(error is CancellationError) else { throw error }
      switch DiscError.sanitized(error) {
      case .missing, .interrupted, .incompleteSearch, .http(403), .http(404), .http(500...599):
        return EpisodeDiscs(work: work, entries: linked, partial: true, season: nil, directRoots: roots)
      default: throw error
      }
    }
    let entries = linked + matching(found, number: selector.number).filter { !roots.contains($0.root) }
    // 直达路径只能证明这一文件。已知集号范围且和详情同编排时，才可作为整季线索。
    let extra = linked.filter { entry in
      entry.verified && entry.range != nil && !found.entries.contains { $0.root == entry.root }
    }
    let season = DiscInventory(work: work, entries: found.entries + extra, partial: found.partial)
    return EpisodeDiscs(work: work, entries: entries, partial: found.partial,
      season: selector.sameOrder ? season : nil, directRoots: roots)
  }

  fileprivate func locateEpisode(using access: DiscAccess, api: APIService) async throws -> BluRayDisc {
    guard let selector = episodeSelector else { throw DiscError.invalidTitle }
    let inventory: DiscInventory
    if let given = self.inventory {
      inventory = given
    } else {
      let direct = try await directDiscs(using: access)
      if let loader = direct.loaders.first, direct.certain {
        return try await Self.prepareEpisode(loader, target: self)
      }
      if !direct.loaders.isEmpty {
        guard !selector.fromQueue else { throw DiscError.changed }
        let entries = direct.loaders.map { DiscInventory.Entry(root: $0.root, range: selector.range, verified: false) }
        let selected = try await chooseDisc(entries, partial: false, access: access)
        return try await Self.prepareEpisode(direct.loaders[selected], target: self)
      }
      guard let work else { throw DiscLookupMiss(reason: .missing) }
      inventory = try await MoviePilotDiscLocator.inventory(work, target: self, access: access, api: api, search: searchLibrary)
    }
    // 用户点选的盘不再按盘号和集号筛掉，打开时仍核对是不是这部剧。
    let entries = inventory.isChosen ? inventory.entries : matching(inventory, number: selector.number).filter {
      searchLibrary || $0.verified && $0.range != nil
    }
    guard let first = entries.first else {
      throw DiscLookupMiss(reason: inventory.partial ? .incompleteSearch : .missing)
    }
    let owner = scope.apiService
    let saved = selector.fromQueue || inventory.isChosen ? nil : owner.flatMap {
      scope.discSearch.preferred(in: inventory, episode: queued?.episode, api: $0)
    }
    let match: DiscInventory.Entry
    var picked = inventory.isChosen
    if picked {
      match = first
    } else if let saved, entries.contains(saved.entry) {
      match = saved.entry
    } else if searchLibrary, let sole = inventory.soleCandidate(in: entries) {
      match = sole
    } else if entries.count == 1, !inventory.partial, first.verified, selector.range != nil, first.range == selector.range,
      version.source.discEdition.identifies(DiscEdition(first.root.editionLabel)) {
      match = first
    } else {
      guard !selector.fromQueue else { throw DiscLookupMiss(reason: .missing) }
      match = entries[try await chooseDisc(entries, partial: inventory.partial, access: access)]
      picked = true
    }
    let libraries = try await access.mountLibraries()
    guard let loader = try await access.episodeLoader(at: match.root, target: self, in: libraries) else { throw DiscError.missing }
    episodeSelector?.range = match.range
    let disc = try await Self.prepareEpisode(loader, target: self)
    if let owner {
      try scope.discSearch.settle(disc, in: inventory, episode: queued?.episode, entry: match,
        expected: match == saved?.entry ? saved?.discID : nil, picked: picked, api: owner)
    }
    return disc
  }

  private func chooseDisc(_ entries: [DiscInventory.Entry], partial: Bool, access: DiscAccess) async throws -> Int {
    let options = DiscLabel.list(entries, library: access.label).map { DiscPicker.Option(title: $0.title, detail: $0.detail) }
    let answer = try await scope.discPicker.choose(options, work: item.seriesName, partial: partial, host: pickerHost,
      canUseOriginal: offersOriginal)
    if answer.original { throw DiscLookupMiss(reason: .missing) }
    guard let index = options.firstIndex(where: { $0.id == answer.id }) else { throw CancellationError() }
    try await access.revalidate()
    return index
  }

  static func prepareEpisode(_ loader: MoviePilotDiscDirectoryLoader, target: VerifiedPlaybackTarget) async throws -> BluRayDisc {
    guard let selector = target.episodeSelector else { throw DiscError.invalidTitle }
    let snapshot = try await loader.load()
    return try await BluRayDisc.prepare(snapshot, independent: true, access: loader.access, selector: selector) {
      try await loader.access.revalidate()
      let roots = try await loader.access.mountLibraries()
      guard let current = try await loader.access.episodeLoader(at: loader.root, target: target, in: roots),
        try await DiscMemory.fingerprint(current.load()) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
  }

  static func resolve(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, explicit: Bool, pickerHost: DiscPicker.Host, expected: LibraryItemExpectation?, offersOriginal: Bool = false,
    searchLibrary: Bool = false, inventory: DiscInventory? = nil) async throws -> BluRayDisc? {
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
    // 只补媒体库没有返回的来源。自动选盘和记忆资格仍只看本人查到的编号。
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
      if let inventory {
        guard explicit, owner.canOfferDiscSearch, version.sources.isEmpty, inventory.work.matchesMovie(ids)
        else { throw DiscError.changed }
        target.inventory = inventory
      }
      target.searchLibrary = searchLibrary
      return try await target.locate(using: owner)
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

  fileprivate func revalidate(checkingMovieRoots: Bool = false) async throws {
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
        guard let series = await PlaybackMetadataLookup.seriesItem(for: current, on: connection, scope: scope)
        else { throw DiscError.seriesUnavailable }
        guard series.externalIDs == ids,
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
    if explicit, current.kind == .episode, version.sources.isEmpty, let emby = connection as? EmbyServerConnection {
      guard current.discMetadata.movieRoots == version.item.discMetadata.movieRoots,
        try await emby.versionsAllowingDisc(for: current, discRequested: true, isPlayback: false) == nil
      else { throw DiscError.changed }
      try scope.check()
      try connection.validateForReading()
      return
    }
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

/// 从本人媒体库的一集出发查到的盘。
struct EpisodeDiscs {
  let work: DiscWork?
  /// 这一集能用的盘，可能一张都没有。
  let entries: [DiscInventory.Entry]
  let partial: Bool
  /// 集号和详情页一致时的整季结果，可以按详情页这一季记住。
  let season: DiscInventory?
  let directRoots: Set<DiscPath>
}

extension DiscAccess {
  func revalidate(checkingMovieRoots: Bool = false) async throws {
    try await checkAuthorization()
    try await target.revalidate(checkingMovieRoots: checkingMovieRoots)
  }

  func confirmMovieReplacement(of resume: DiscHomeBookmark.Selection, with disc: BluRayDisc) async throws {
    try await checkAuthorization()
    guard let (work, _) = disc.selectedMovie,
      let store = DiscWatchProgress.positions(on: target.connection, scope: target.scope),
      store.server == resume.partition, let saved = store.all[resume.key],
      saved.context?.discBookmark == resume.bookmark else { throw DiscError.changed }
    let length = Duration.seconds(disc.durationSeconds).formatted(.runtime)
    let option = DiscPicker.Option(title: "播放当前原盘 · \(length)", detail: "原盘有变化，无法沿用上次的播放位置。")
    let decision = try await target.scope.discPicker.choose([option], work: work.titles.first, partial: false,
      host: target.pickerHost)
    guard decision.id == option.id else { throw CancellationError() }
    try await disc.recheck()
    try await checkAuthorization()
    guard DiscWatchProgress.positions(on: target.connection, scope: target.scope)?.server == store.server
    else { throw DiscError.changed }
    if !store.detachBookmark(resume.key, matching: saved) { disc.selectionNotSaved() }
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
    let loader: MoviePilotDiscDirectoryLoader
    let edition: DiscEdition
    let exact: Bool
    var suggested = false
    var remembered = false
    var nfo: DiscNFOAnchor?
    var location: Data { DiscMemory.digest([loader.root.value]) }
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

  static func prepare(_ target: VerifiedPlaybackTarget, using api: APIService, proxy: AdminSessionProxy? = nil,
    verify: @escaping @MainActor () throws -> Void = {}) async throws -> BluRayDisc {
    guard let owner = target.scope.apiService else { throw CancellationError() }
    let access = DiscAccess(api: api, owner: owner, target: target, proxy: proxy,
      settings: api.verifiedDiscSettings, verify: verify)
    let disc: BluRayDisc
    if target.item.kind == .episode {
      disc = try await target.locateEpisode(using: access, api: api)
    } else if let inventory = target.inventory {
      disc = try await open(inventory, episode: nil, access: access, connection: nil, fromQueue: false)
    } else {
      let history = api.accessPolicy.canViewHistory ? api : nil
      let identity = owner.discAccount.flatMap { member in
        api.discAccount.map { reader in LibraryRecognitionHistory.digest([member, reader]) }
      }
      let locator = Self(target: target, access: access, owner: owner, history: history,
        readerData: api.accountData, bookmarkScope: identity)
      disc = try await locator.prepare()
    }
    try await access.checkAuthorization()
    return disc
  }

  /// 只有用户发起的查找才允许在具体目标之外枚举媒体库。
  static func inventory(_ work: DiscWork, scope: PlaybackScope, search: Bool = true,
    additionalIDs: [String: String] = [:], enteredRoot: DiscPath? = nil,
    mappedRoots: (@MainActor @Sendable (DiscSettings) async throws -> [DiscPath])? = nil) async throws -> DiscInventory {
    guard let owner = scope.apiService else { throw DiscError.unavailable }
    return try await owner.readingDiscs(retry: search) { api in
      let connection = try DiscLibraryConnection(scope: scope, searching: true)
      let target = VerifiedPlaybackTarget.local(work: work, episode: nil, connection: connection, scope: scope,
        additionalIDs: additionalIDs)
      let access = DiscAccess(api: api, owner: owner, target: target, proxy: api === owner ? nil : owner.adminSessionProxy,
        settings: api.verifiedDiscSettings, verify: {})
      if let root = enteredRoot {
        let libraries = try await access.nfoLibraries()
        guard work.season == nil, libraries.contains(where: { root.inside($0) }) else { throw DiscError.mapping }
        guard let loader = try await MoviePilotDiscDirectoryLoader.locate(root, access: access) else { throw DiscError.missing }
        let evidence = try await access.nfoFinder(for: target).inspect(root, libraries: libraries, loaded: loader)
        guard evidence != .rejected else { throw DiscError.missing }
        try await access.checkAuthorization()
        return DiscInventory(work: work, entries: [.init(root: root, range: nil, verified: evidence == .identified)], partial: true)
      }
      let settings = access.settings
      var paths: [DiscPath]? = []
      if let mappedRoots, work.season == nil, !settings.mappings.isEmpty {
        // 映射是额外的线索。媒体服务器超时不能让原来的整理记录和目录查找一起失败。
        paths = await PlaybackMetadataLookup.withinTimeout(.seconds(MediaServerHTTP.quickTimeout)) {
          try? await mappedRoots(settings)
        }
        try scope.check()
      }
      return try await inventory(work, target: target, access: access, api: api, search: search, mapped: paths)
    }
  }

  fileprivate static func inventory(_ work: DiscWork, target: VerifiedPlaybackTarget, access: DiscAccess,
    api: APIService, search: Bool, mapped: [DiscPath]? = []) async throws -> DiscInventory {
    let scope = target.scope
    let connection = target.connection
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
          guard let record = DiscSearchStore.Record(row), record.season == work.season,
            record.group == work.group || target.episodeSelector?.matchesOtherGroup(record) == true else { return nil }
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
    let serverNumbered = target.item.kind == .episode && !(connection is DiscLibraryConnection)
      && target.item.seasonNumber == work.season && (target.item.episodeNumber ?? 0) > 0
    let result = try await access.nfoFinder(for: target).inventory(work: work, libraries: libraries,
      history: history, hints: scope.libraryHints(for: work), search: search, serverNumbered: serverNumbered,
      mapped: mapped ?? [])
    try connection.validateForReading()
    return DiscInventory(work: work, entries: result.entries, partial: result.partial || historyIncomplete || mapped == nil)
  }

  private static func records(for work: DiscWork, scope: PlaybackScope, api: APIService,
    refresh: Bool) async throws -> (rows: [DiscHistory], partial: Bool) {
    func query() async throws -> (rows: [DiscHistory], partial: Bool) {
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
    return try await scope.discRecords.value(for: work.historyKey, forceRefresh: refresh, validate: { try scope.check() }) {
      try await query()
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
    let access = DiscAccess(api: api, owner: api, target: target, proxy: nil,
      settings: api.verifiedDiscSettings, verify: {})
    return try await open(inventory, episode: episode, access: access, connection: connection, fromQueue: fromQueue)
  }

  private static func open(_ inventory: DiscInventory, episode: QueuedEpisode?, access: DiscAccess,
    connection: DiscLibraryConnection?, fromQueue: Bool) async throws -> BluRayDisc {
    let target = access.target
    let scope = target.scope
    guard let api = scope.apiService else { throw DiscError.unavailable }
    let work = inventory.work
    let options = inventory.candidates(for: episode?.episode)
    guard let first = options.first else { throw DiscError.missing }
    let chosen: DiscInventory.Entry
    let saved = fromQueue || inventory.resume != nil || inventory.isChosen ? nil
      : scope.discSearch.preferred(in: inventory, episode: episode?.episode, api: api)
    var picked = inventory.isChosen
    if picked {
      chosen = first
    } else if let saved {
      chosen = saved.entry
    } else if let sole = inventory.soleCandidate(in: options), !fromQueue || !inventory.partial {
      chosen = sole
    } else {
      guard !fromQueue else { throw DiscError.changed }
      let choices = DiscLabel.list(options, library: access.label).map {
        DiscPicker.Option(title: $0.title, detail: $0.detail, remembers: !work.ids.isEmpty)
      }
      let decision = try await scope.discPicker.choose(choices, work: work.titles.first, partial: inventory.partial, host: .player)
      guard let index = choices.firstIndex(where: { $0.id == decision.id }) else { throw CancellationError() }
      chosen = options[index]
      picked = true
    }
    func reload() async throws -> DiscSnapshot {
      if connection == nil { try await access.revalidate() }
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
    var selector = episode?.episode.episodeNumber.map { number in
      DiscEpisodeSelector(number: number, range: chosen.range, runtime: episode?.episode.runtimeMinutes.map { Double($0) * 60 }, fromQueue: fromQueue)
    }
    selector?.includeRuntimes(episode)
    selector?.asksAgain = inventory.asksAgain
    let disc = try await BluRayDisc.prepare(snapshot, independent: true, access: access, selector: selector,
      resume: inventory.resume) {
      guard try await DiscMemory.fingerprint(reload()) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
    try await access.checkAuthorization()
    if let resume = inventory.resume, disc.timeline != resume.timeline { picked = true }
    try scope.discSearch.settle(disc, in: inventory, episode: episode?.episode, entry: chosen,
      expected: saved?.discID, picked: picked, api: api) {
      try connection?.confirm(chosen, discID: disc.discID, range: disc.episodeRange, fromQueue: fromQueue)
    }
    return disc
  }

  private func roots() async throws -> (paths: [DiscPath], partial: Bool) {
    guard let history else { return ([], false) }
    var names: [String] = []
    for title in [target.item.name, target.item.discMetadata.originalTitle] {
      if let title = title?.nilIfBlank, !names.contains(title) { names.append(title) }
    }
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
          record.matches(ids: target.ids, title: item.name, year: year, allowTitle: true,
            additionalIDs: target.additionalIDs) else { continue }
        let edition = DiscEdition(root.editionLabel)
        guard !target.edition.conflicts(with: edition) else { continue }
        if paths.count >= 16 { partial = true; continue }
        paths.append(root)
      }
      if let total = batch.total, (page - 1) * 100 + batch.list.count < total, batch.list.count < 100 { partial = true }
      if batch.list.count == 100, batch.total.map({ page * 100 < $0 }) ?? true { queue.append((term, page + 1)) }
    }
    return (paths, partial || !queue.isEmpty)
  }

  private var editionKey: String {
    DiscMemory.editionKey(for: target.version.source, additionalIDs: target.additionalIDs)
  }

  // 密钥只进入读盘账号的分区。切换管理员后不能解开另一位管理员确认的路径。
  private func sealedMemory(for candidate: Candidate, key: DiscMemory.Key, fingerprint: Data) throws -> DiscMemory {
    guard let profile = bookmarkScope else { throw DiscError.memory }
    var record = DiscMemory(key: key, ids: target.ids, location: candidate.location, fingerprint: fingerprint)
    record.nfo = candidate.nfo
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
    guard let loader = try await MoviePilotDiscDirectoryLoader.locate(root, access: access, selected: selected) else { return nil }
    if anchor == nil {
      var libraries = Set<DiscPath>()
      if root.possibleMovieParent != nil {
        do { libraries = try await access.mountLibraries() }
        catch {
          try target.scope.check()
          try target.connection.validateForReading()
          // 盘根已获准读取。库列表暂时不可用时只核对盘内元数据。
          guard Self.temporaryCheckFailure(error) else { throw error }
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
    func add(_ root: DiscPath, exact: Bool, suggested: Bool = false, remembered: Bool = false, nfo: DiscNFOAnchor? = nil) async throws {
      guard seen.insert(root).inserted else { return }
      let edition = DiscEdition(root.editionLabel)
      guard !target.edition.conflicts(with: edition),
        let loader = try await movieLoader(root, anchor: nfo, selected: exact || remembered) else { return }
      candidates.append(Candidate(loader: loader, edition: edition, exact: exact, suggested: suggested,
        remembered: remembered, nfo: nfo))
    }
    if let saved, let profile = bookmarkScope,
      let secret = readerData.decoded(Data.self, for: .bluRayBookmarkKey),
      let root = saved.root(secret: secret, profile: profile, edition: editionKey, mapped: mapped), !pinned || paths.contains(root) {
      // 旧版本给普通用户记过「整理记录」锚点，和没有锚点一样按当前目录核对。
      let anchor = saved.nfo == .history ? nil : saved.nfo
      var eligible = true
      if possibleSavedMounts.contains(root) || anchor == .mount || anchor == .identifiedMount {
        let evidence = try await access.inspectMount(root, target: target, libraries: access.mountLibraries())
        eligible = possibleSavedMounts.contains(root) && (evidence == .identified
          || (anchor != .identifiedMount && evidence == .unmarked))
      } else if let anchor {
        let finder = access.nfoFinder(for: target)
        let roots = try await access.nfoLibraries()
        eligible = try await finder.confirm(root, anchor: anchor, libraries: roots)
        if !eligible, !finder.partial, roots.contains(where: { root.inside($0) }) {
          try target.scope.check()
          forget(saved)
        }
      }
      if eligible {
        do { try await add(root, exact: mapped == root, remembered: true, nfo: anchor) }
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
    for root in paths {
      do { try await add(root, exact: root == mapped) }
      catch { try target.scope.check(); try scan.skip(error) }
    }
    if !candidates.isEmpty { return (candidates, scan.partial) }
    // 显式映射失效时，其他位置只供选盘，不自动换库。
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
            // 同一路径后缀出现在不同媒体库时，目录名不能证明是同一份原盘。
            let otherLibrary = libraries.contains { library in
              !root.inside(library) && paths.contains(where: { $0.inside(library) })
            }
            let identified = evidence == .identified
            try await add(root, exact: false, suggested: !identified && (otherLibrary || guesses.count > 1),
              nfo: identified ? .identifiedMount : .mount)
          } catch { try target.scope.check(); try mappedScan.skip(error) }
        }
        if !candidates.isEmpty { return (candidates, pinned || mappedScan.partial) }
        // 猜测的目录不存在时 MP 也可能回 403，不能挡住其他库的路径选项。
        scan.partial = scan.partial || mappedScan.partial
      } catch { try target.scope.check(); try scan.skip(error) }
    }
    let found = try await roots()
    // 其他挂载点没查完不影响已找到的明确整理记录，但不能用空结果清除版本记忆。
    let incompleteMounts = scan.partial
    scan.partial = pinned || found.partial
    for root in found.paths {
      do { try await add(root, exact: false) }
      catch {
        try target.scope.check()
        try scan.skip(error)
      }
    }
    if !candidates.isEmpty { return (candidates, scan.partial) }
    // 只有用户点了查找才列目录。普通播放、续播和服务器回退都不在这里扫描媒体库。
    if target.searchLibrary {
      let libraries = try await access.nfoLibraries()
      let finder = access.nfoFinder(for: target)
      for hit in try await finder.search(libraries: libraries, explicit: true) {
        do { try await add(hit.root, exact: false, nfo: hit.anchor) }
        catch { try target.scope.check(); try scan.skip(error) }
      }
      scan.partial = scan.partial || finder.partial
      if !candidates.isEmpty { return (candidates, scan.partial) }
    }
    // 库根也改了名字时，只把保留片名和盘号的目录作为选项。
    if !paths.isEmpty, !scan.denied {
      let libraries = try await access.mountLibraries()
      let guesses = Set(paths.flatMap { $0.possibleLocations(under: libraries) }).subtracting(seen)
      if guesses.count > 16 { scan.partial = true }
      var suggestions = Discovery()
      for root in guesses.sorted(by: { $0.value < $1.value }).prefix(16) {
        do {
          guard let candidate = try await suggestedCandidate(at: root) else { continue }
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
    guard !candidates.isEmpty else {
      let complete = !partial && history != nil && target.item.name?.nilIfBlank != nil
      throw DiscLookupMiss(reason: partial ? .incompleteSearch : .missing, confirmedAbsent: complete)
    }
    if !target.explicit, !target.version.source.isBluRayFolder, saved == nil {
      throw DiscLookupMiss(reason: .missing)
    }
    let certain = candidates.filter {
      guard !$0.suggested else { return false }
      switch $0.nfo {
      case .mount, .identifiedMount: return true
      case .tagged: return target.edition.identifies($0.edition)
      case nil: return $0.exact || target.edition.identifies($0.edition)
      default: return false
      }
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
    if target.explicit || !confirmed { try await access.revalidate(checkingMovieRoots: !target.movieRoots.isEmpty) }
    let snapshot: DiscSnapshot
    if let preloaded {
      snapshot = preloaded
    } else if target.explicit || !confirmed {
      try await access.checkAuthorization()
      try await access.confirmNFO(selected.nfo, root: selected.loader.root, target: target)
      guard let fresh = try await movieLoader(selected.loader.root, anchor: selected.nfo)
      else { throw DiscError.changed }
      snapshot = try await fresh.load()
    } else { snapshot = try await selected.loader.load() }
    // 记住的是选盘意图，不能因此把单流的进度升级成整盘进度。
    let numberedCopy = selected.edition.number != nil && !selected.exact && !target.edition.identifies(selected.edition)
    let independent = target.version.isSeparateDisc || numberedCopy
      || selected.nfo != nil || (!selected.exact && (!confirmed || selected.remembered || selected.edition.cut != target.edition.cut))
    let disc = try await BluRayDisc.prepare(snapshot, independent: independent, access: access) {
      [target, access, root = selected.loader.root, nfo = selected.nfo] in
      try await access.revalidate(checkingMovieRoots: !target.movieRoots.isEmpty)
      try await access.confirmNFO(nfo, root: root, target: target)
      guard let loader = try await self.movieLoader(root, anchor: nfo) else { throw DiscError.changed }
      let current = try await loader.load()
      guard await DiscMemory.fingerprint(current) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
    try target.scope.check()
    guard access.lifetime.valid else { throw DiscError.scope }
    if remember, let key = target.memoryKey {
      let fingerprint = await DiscMemory.fingerprint(snapshot)
      try await access.checkAuthorization()
      do {
        guard var current = try? (owner.accountData.readDecoded([DiscMemory].self, for: .bluRayMemory) ?? []) else {
          throw DiscError.memory
        }
        current.removeAll { $0.key == key }
        current.append(try sealedMemory(for: selected, key: key, fingerprint: fingerprint))
        guard owner.accountData.save(Array(current.suffix(128)), for: .bluRayMemory) else { throw DiscError.memory }
      } catch DiscError.memory { disc.selectionNotSaved() }
    }
    return disc
  }

  nonisolated static func temporaryCheckFailure(_ error: Error) -> Bool {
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

  /// 只保留片名和盘号的目录，也要核对过才能列出来。
  private func suggestedCandidate(at path: DiscPath) async throws -> Candidate? {
    let edition = DiscEdition(path.editionLabel)
    guard !target.edition.conflicts(with: edition),
      let loader = try await MoviePilotDiscDirectoryLoader.locate(path, access: access) else { return nil }
    let libraries = try await access.nfoLibraries()
    guard try await access.nfoFinder(for: target).confirm(path, anchor: .entered, libraries: libraries) else { return nil }
    return Candidate(loader: loader, edition: edition, exact: false, suggested: true, nfo: .entered)
  }

  private func prompt(_ candidates: [Candidate], partial: Bool) async throws -> (Candidate, Bool) {
    try target.scope.check()
    guard access.lifetime.valid else { throw DiscError.scope }
    let remembers = target.memoryKey != nil && bookmarkScope != nil && !target.ids.isEmpty
    let previous = candidates.first(where: \.remembered)?.loader.root
    let options = DiscLabel.list(candidates.map { .init(root: $0.loader.root, range: nil, verified: false) },
      library: access.label, note: { $0 == previous ? "上次选的" : nil })
      .map { DiscPicker.Option(title: $0.title, detail: $0.detail, remembers: remembers) }
    let decision = try await target.scope.discPicker.choose(options, work: target.item.name, partial: partial, host: target.pickerHost,
      canUseOriginal: target.offersOriginal || (!target.explicit && target.version.source.isBluRayFolder))
    if decision.original {
      try await target.revalidate()
      throw DiscLookupMiss(reason: .missing)
    }
    guard let index = options.firstIndex(where: { $0.id == decision.id }) else { throw CancellationError() }
    return (candidates[index], remembers)
  }
}
