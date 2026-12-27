import CryptoKit
import Foundation

/// 只有定位期的未命中允许回到选中版本的原播放通道。
struct DiscLookupMiss: Error {
  let reason: DiscError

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
  let pickerHost: DiscPicker.Host
  let memoryKey: DiscMemory.Key?
  private(set) var movieRoots = Set<DiscPath>()

  private init(scope: PlaybackScope, connection: any MediaServerConnection, version: PlaybackVersion,
    item: ServerMediaItem, ids: [String: String], additionalIDs: [String: String], explicit: Bool,
    pickerHost: DiscPicker.Host, memoryKey: DiscMemory.Key?) {
    self.scope = scope
    self.connection = connection
    self.version = version
    self.item = item
    self.ids = ids
    self.additionalIDs = additionalIDs
    self.explicit = explicit
    self.pickerHost = pickerHost
    self.memoryKey = memoryKey
  }

  var edition: DiscEdition {
    guard !version.sources.isEmpty else { return DiscEdition(nil) }
    let hint = version.source.discHint
    return DiscEdition(hint.rawName ?? version.source.name, DiscPath.root(hint.path, directory: true)?.editionLabel)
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

  static func fresh(_ requested: ServerMediaItem, connection: any MediaServerConnection) async throws -> ServerMediaItem {
    try connection.validateForReading()
    let item: ServerMediaItem?
    if let mp = connection as? MoviePilotServerConnection {
      // can_play 描述媒体服务器的单流能力。这里仍须由本人成功读取电影详情。
      item = try await mp.client.detail(requested.id, forceRefresh: true)?.item()
    } else {
      item = try await connection.item(id: requested.id, timeout: nil)
    }
    try connection.validateForReading()
    guard let item, item.id == requested.id, item.kind == .movie, requested.kind == .movie,
      !item.discMetadata.denied, let ids = item.discMetadata.identities(item.externalIDs),
      let expected = requested.discMetadata.identities(requested.externalIDs),
      expected.allSatisfy({ ids[$0.key] == $0.value }) else { throw DiscError.scope }
    return item
  }

  static func resolve(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, explicit: Bool, pickerHost: DiscPicker.Host, expected: LibraryItemExpectation?) async throws -> BluRayDisc? {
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
    let item = try await fresh(version.item, connection: connection)
    try scope.check()
    guard let ids = item.discMetadata.identities(item.externalIDs),
      expected?.accepts(item, strict: false) != false else { throw DiscError.scope }
    // 只补媒体库没有返回的来源。代读、自动选盘和记忆资格仍只看本人查到的编号。
    let additional = expected?.externalIDs.filter { ids[$0.key] == nil } ?? [:]
    let target = Self(scope: scope, connection: connection, version: version, item: item,
      ids: ids, additionalIDs: additional, explicit: explicit, pickerHost: pickerHost, memoryKey: key)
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
  private let delegated: Bool

  static func prepare(_ target: VerifiedPlaybackTarget, using api: APIService, proxy: AdminSessionProxy? = nil,
    verify: @escaping @MainActor () throws -> Void = {}) async throws -> BluRayDisc {
    guard let owner = target.scope.apiService else { throw CancellationError() }
    let delegated = proxy != nil
    let settings = api.canRequestSuperUserEndpoints ? api.verifiedDiscSettings : DiscSettings()
    var shared = Set<DiscPath>()
    if delegated {
      guard api.canRequestSuperUserEndpoints, !settings.trustedRoots.isEmpty, !target.ids.isEmpty,
        api.baseURL == owner.baseURL else { throw DiscLookupMiss(reason: .unavailable) }
      let trusted = Set(settings.trustedRoots.compactMap(DiscPath.init))
      let current: [DiscLibrary]
      do { current = try await api.discLibraries() }
      catch { throw try DiscLookupMiss.classify(error) }
      shared = trusted.intersection(current.compactMap(\.root))
      guard !shared.isEmpty else { throw DiscLookupMiss(reason: .unavailable) }
    }
    let access = DiscAccess(api: api, owner: owner, target: target, proxy: proxy,
      shared: shared, settings: settings, verify: verify)
    let history = owner.accessPolicy.canViewHistory ? owner : (delegated && api.accessPolicy.canViewHistory ? api : nil)
    let identity = owner.discAccount.flatMap { member in
      api.discAccount.map { reader in LibraryRecognitionHistory.digest([member, reader]) }
    }
    let locator = Self(target: target, access: access, owner: owner, history: history,
      readerData: api.accountData, bookmarkScope: identity, delegated: delegated)
    return try await locator.prepare()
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
        guard let root = record.root, !paths.contains(root), access.allows(root),
          record.matches(ids: target.ids, title: item.name, year: year, allowTitle: !delegated,
            additionalIDs: target.additionalIDs) else { continue }
        if delegated, let year, let recorded = record.year, year != recorded { continue }
        if paths.count < 16 { paths.append(root) } else { partial = true }
      }
      if let total = batch.total, page * 100 < total, batch.list.count < 100 { partial = true }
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
    let secret: Data
    if let existing = readerData.decoded(Data.self, for: .bluRayBookmarkKey) {
      secret = existing
    } else {
      secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
      guard readerData.save(secret, for: .bluRayBookmarkKey) else { throw DiscError.memory }
    }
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

  private func locate(saved: DiscMemory?) async throws -> (candidates: [Candidate], partial: Bool) {
    let mapped = try mappedSource()
    var candidates: [Candidate] = []
    var seen = Set<DiscPath>()
    func add(_ root: DiscPath, exact: Bool, remembered: Bool = false, nfo: DiscNFOAnchor? = nil) async throws {
      guard seen.insert(root).inserted else { return }
      let edition = DiscEdition(root.editionLabel)
      guard !target.edition.conflicts(with: edition),
        let loader = try await MoviePilotDiscDirectoryLoader.locate(root, access: access) else { return }
      candidates.append(Candidate(loader: loader, edition: edition, exact: exact, remembered: remembered, nfo: nfo))
    }
    if let saved, let profile = bookmarkScope,
      let secret = readerData.decoded(Data.self, for: .bluRayBookmarkKey),
      let root = saved.root(secret: secret, profile: profile, edition: editionKey, mapped: mapped),
      access.allows(root) {
      var eligible = true
      if let anchor = saved.nfo {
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
    if !target.movieRoots.isEmpty {
      var scan = Discovery()
      for path in target.movieRoots.sorted(by: { $0.value < $1.value }) {
        do {
          let root = try access.settings.mapped(path, server: target.connection.serverName)
          try await add(root, exact: true)
        } catch {
          try target.scope.check()
          try scan.skip(error)
        }
      }
      if !candidates.isEmpty { return (candidates, scan.partial) }
      if scan.denied { throw DiscError.http(403) }
    }
    if let mapped {
      try await add(mapped, exact: true)
      if !candidates.isEmpty && !target.explicit { return (candidates, false) }
    }
    let found = try await roots()
    var scan = Discovery(partial: found.partial)
    for root in found.paths {
      do { try await add(root, exact: false) }
      catch {
        try target.scope.check()
        try scan.skip(error)
      }
    }
    if !candidates.isEmpty { return (candidates, scan.partial) }
    let extra = try await fromNFO(excluding: [])
    if extra.candidates.isEmpty && scan.denied { throw DiscError.http(403) }
    return (extra.candidates, scan.partial || extra.partial)
  }

  private func fromNFO(excluding existing: [Candidate]) async throws -> (candidates: [Candidate], partial: Bool) {
    try target.scope.check()
    let libraries = try await access.nfoLibraries()
    let finder = access.nfoFinder(for: target)
    let matches = try await finder.search(libraries: libraries, explicit: target.explicit)
    var results = [Candidate]()
    let known = Set(existing.map { $0.loader.root })
    var scan = Discovery(partial: finder.partial)
    for hit in matches where !known.contains(hit.root) {
      let edition = DiscEdition(hit.root.editionLabel)
      guard !target.edition.conflicts(with: edition) else { continue }
      do {
        if let loader = try await MoviePilotDiscDirectoryLoader.locate(hit.root, access: access) {
          results.append(Candidate(loader: loader, edition: edition, exact: false, nfo: hit.anchor))
        }
      } catch {
        try target.scope.check()
        try scan.skip(error)
      }
    }
    if results.isEmpty && scan.denied { throw DiscError.http(403) }
    return (results, scan.partial)
  }

  private func prepare() async throws -> BluRayDisc {
    let memory = owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory) ?? []
    let saved = target.explicit ? nil : memory.first { $0.key == target.memoryKey && $0.ids == target.ids }
    let candidates: [Candidate]
    let partial: Bool
    do {
      (candidates, partial) = try await locate(saved: saved)
    } catch { throw try DiscLookupMiss.classify(error) }
    guard !candidates.isEmpty else { throw DiscLookupMiss(reason: partial ? .incompleteSearch : .missing) }
    if !target.explicit, !target.version.source.isBluRayFolder, saved == nil {
      throw DiscLookupMiss(reason: .missing)
    }
    let certain = candidates.filter { $0.nfo == nil && ($0.exact || target.edition.identifies($0.edition)) }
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
    } else if !target.explicit, saved == nil, !partial, let only = certain.first, certain.count == 1,
      only.exact || (!target.ids.isEmpty && target.version.source.isBluRayFolder) {
      selected = only
      confirmed = true
    } else {
      (selected, remember) = try await prompt(candidates, partial: partial)
    }
    if target.explicit || !confirmed { try await target.revalidate(checkingMovieRoots: selected.exact) }
    let snapshot: DiscSnapshot
    if let preloaded {
      snapshot = preloaded
    } else if target.explicit || !confirmed {
      try await access.confirmLibrary(selected.loader.root)
      try await access.confirmNFO(selected.nfo, root: selected.loader.root, target: target)
      guard let fresh = try await MoviePilotDiscDirectoryLoader.locate(selected.loader.root, access: access)
      else { throw DiscError.changed }
      snapshot = try await fresh.load()
    } else { snapshot = try await selected.loader.load() }
    // 记住的是选盘意图，不能因此把单流的进度升级成整盘进度。
    let independent = target.version.isSeparateDisc || selected.edition.number != nil
      || selected.nfo != nil || (!selected.exact && (!confirmed || selected.remembered || selected.edition.cut != target.edition.cut))
    let disc = try await BluRayDisc.prepare(snapshot, independent: independent, target: target) {
      [target, access, root = selected.loader.root, nfo = selected.nfo, exact = selected.exact] in
      try await target.revalidate(checkingMovieRoots: exact)
      try await access.confirmNFO(nfo, root: root, target: target)
      guard let loader = try await MoviePilotDiscDirectoryLoader.locate(root, access: access) else { throw DiscError.changed }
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

  private func prompt(_ candidates: [Candidate], partial: Bool) async throws -> (Candidate, Bool) {
    var available = candidates
    var incomplete = partial
    var canSearchMore = target.explicit && candidates.allSatisfy { $0.nfo == nil }
    var emptySearch = false
    while true {
      try target.scope.check()
      guard access.lifetime.valid else { throw DiscError.scope }
      let options = available.enumerated().map { index, entry in
        let source = entry.nfo != nil ? "NFO" : (entry.exact ? "当前版本" : (entry.remembered ? "已记忆的位置" : "整理记录"))
        let label = entry.edition.displayLabel(for: entry.loader.root.editionLabel) + " · \(source) \(index + 1)"
        return DiscPicker.Option(id: entry.id, label: label,
          canRemember: target.memoryKey != nil && bookmarkScope != nil && !target.ids.isEmpty)
      }
      let decision = try await target.scope.discPicker.choose(options, partial: incomplete, host: target.pickerHost,
        canSearchMore: canSearchMore, searchedMore: emptySearch)
      if let chosen = available.first(where: { $0.id == decision.id }) { return (chosen, decision.remember) }
      guard decision.id == nil, canSearchMore else { throw CancellationError() }
      canSearchMore = false
      do {
        try await target.revalidate()
      } catch {
        // 补查前暂时连不上时保留选项。任何选盘决定仍须完整复核，不能沿用过期的授权。
        try target.scope.check()
        try target.connection.validateForReading()
        guard Self.temporaryCheckFailure(error) else { throw error }
        incomplete = true
        continue
      }
      do {
        let extra = try await fromNFO(excluding: available)
        emptySearch = extra.candidates.isEmpty && !extra.partial
        incomplete = incomplete || extra.partial
        available += extra.candidates
      } catch is CancellationError { throw CancellationError() }
      catch {
        try target.scope.check()
        try target.connection.validateForReading()
        guard access.lifetime.valid else { throw DiscError.scope }
        switch DiscError.sanitized(error) {
        case .scope, .playbackDenied, .http(401), .http(429): throw error
        default: incomplete = true
        }
      }
    }
  }
}
