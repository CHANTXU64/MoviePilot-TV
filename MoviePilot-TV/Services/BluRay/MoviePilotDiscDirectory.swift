import AetherEngine
import Combine
import Foundation

nonisolated struct DiscFileItem: Codable, Hashable, Sendable {
  static let metadataLimit: Int64 = 2 * 1024 * 1024
  let storage: String
  let path: String
  let type: String
  let name: String
  var size: Int64?
  var fileid: String?
  var modify_time: Double?
  var modify_time_ns: String?
  var change_time_ns: String?

  var isReadable: Bool {
    storage == "local" && type == "file" && (size ?? 0) > 0 && DiscPath(path)?.name == name
  }

  static func directory(_ path: DiscPath) -> Self {
    Self(storage: "local", path: path.value + "/", type: "dir", name: path.name)
  }

  /// FileItem-Output 的纳秒字段是十进制字符串，FileItem-Input 收整数。全程避开浮点转换。
  struct Input: Codable {
    let storage, path, type, name: String
    let size: Int64?
    let fileid: String?
    let modify_time: Double?
    let modify_time_ns, change_time_ns: Int64?
  }

  func storageRequestBody() throws -> Data {
    func nanoseconds(_ text: String) throws -> Int64 {
      guard let value = Int64(text) else { throw DiscError.malformed }
      return value
    }
    return try JSONEncoder().encode(Input(
      storage: storage, path: path, type: type, name: name, size: size, fileid: fileid, modify_time: modify_time,
      modify_time_ns: try modify_time_ns.map(nanoseconds), change_time_ns: try change_time_ns.map(nanoseconds)))
  }

  func sameFile(as other: Self) -> Bool {
    self == other && path.utf8.elementsEqual(other.path.utf8)
  }
}

nonisolated struct DiscMetadataKey: Hashable, Sendable {
  let reader: APIServiceSessionSnapshot
  let path: Data
  let file: DiscFileItem

  init?(_ file: DiscFileItem, reader: APIServiceSessionSnapshot) {
    guard file.isReadable, let size = file.size, size <= 64 * 1024,
      file.modify_time_ns?.nilIfBlank != nil || file.change_time_ns?.nilIfBlank != nil || (file.modify_time ?? 0) > 0,
      ["clpi", "mpls"].contains((file.name as NSString).pathExtension.lowercased()) else { return nil }
    self.reader = reader
    path = Data(file.path.utf8)
    self.file = file
  }
}

nonisolated struct DiscLibrary: Decodable, Hashable, Sendable {
  var name: String?
  let library_path: String?
  let library_storage: String?
  var media_type: String?
  var library_type_folder: Bool?
  var library_category_folder: Bool?

  var root: DiscPath? { library_storage == "local" ? DiscPath(library_path) : nil }
}

enum DiscAuthorization {
  case valid, waiting, revoked

  static func status(for service: APIService, since minimum: String) -> Self {
    guard service.isValid else { return .revoked }
    if service.backendVersion.confirmed != nil, !service.backendVersion.confirmedSupports(minimum) { return .revoked }
    return service.session.ownership.credentialRejected != true && service.backendVersion.supportsReadScope(since: minimum)
      ? .valid : .waiting
  }
}

extension APIService {
  var discAccount: String? {
    guard isValid, session.canMaintainAccount, let account = session.account else { return nil }
    return LibraryRecognitionHistory.digest([account.key])
  }

  var verifiedDiscSettings: DiscSettings {
    let stored = accountData.decoded(DiscSettings.self, for: .bluRaySettings) ?? DiscSettings()
    return stored.verified(for: discAccount)
  }

  var canOfferDiscSearch: Bool {
    if canReadLocalDisc { return true }
    guard supportsVerifiedStorageList, backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion),
      let adminSessionProxy else { return false }
    return adminSessionProxy.availability != .absent
  }

  var canReadLocalDisc: Bool {
    backendVersion.confirmed != nil && discAuthorization == .valid
  }

  var discAuthorization: DiscAuthorization {
    guard isValid, canRequestSuperUserEndpoints || accessPolicy.allows(.fileManager) else { return .revoked }
    let minimum = canRequestSuperUserEndpoints ? InAppPlaybackAvailability.directMinimumVersion
      : InAppPlaybackAvailability.fileManagerDiscMinimumVersion
    return .status(for: self, since: minimum)
  }

  func discLibraries(continuing: Bool = false) async throws -> [DiscLibrary] {
    guard continuing ? discAuthorization == .valid : canReadLocalDisc else { throw DiscError.unavailable }
    let path = try buildEndpoint(path: "/storage/directories", params: ["directory_type": "library", "storage_type": "local"])
    let data = try await bearerRequest(endpoint: path)
    let libraries = try await decodeOrUnwrap([DiscLibrary].self, from: data)
    return libraries.filter { $0.root != nil }
  }

  /// Lite 缺少服务端核验目录范围的接口。代读和旁车核对都不能改用普通目录查询。
  var supportsVerifiedStorageList: Bool { backendEdition == .standard }

  func localStorageItems(_ file: DiscFileItem, verified: Bool, continuing: Bool = false) async throws -> [DiscFileItem] {
    guard file.storage == "local" else { throw DiscError.scope }
    let data = try await bearerRequest(semantics: .queryPost, body: file.storageRequestBody()) {
      guard continuing ? discAuthorization == .valid : canReadLocalDisc else { throw DiscError.scope }
      guard !verified || supportsVerifiedStorageList else { throw DiscError.unavailable }
      return verified ? "/storage/agent/list" : "/storage/list"
    }
    return try await decodeOrUnwrap([DiscFileItem].self, from: data)
  }
}

/// 生命周期跟随播放目标。用于读盘的服务只能由定位器在核实本人或管理员授权后绑定。
@MainActor
final class DiscAccess {
  nonisolated let lifetime = DiscLifetime()
  private weak var api: APIService?
  private weak var owner: APIService?
  private var lastVideoCheck: VideoCheck?

  /// 仅复用上次完整核对的同片段。续取不会延长有效期，响应仍须通过 If-Range 和版本校验。
  struct VideoCheck {
    let file: DiscFileItem
    let revision: DiscRevision
    let owner, reader: UUID
    let time: ContinuousClock.Instant

    func permits(_ file: DiscFileItem, video: MPStorageTransfer.Video, owner: UUID, reader: UUID,
      now: ContinuousClock.Instant = .now) -> Bool {
      video.continuesWindow && video.start > 0 && video.revision === revision && revision.ifRange != nil
        && file.sameFile(as: self.file) && self.owner == owner && self.reader == reader
        && time.duration(to: now) < .seconds(10)
    }
  }
  private let checkOwner: @MainActor () throws -> Void
  private var subscriptions = Set<AnyCancellable>()
  private let authorization: @MainActor () -> DiscAuthorization
  private var renewal: SharedResult<Void>?
  private var recoveryTimer: Task<Void, Never>?
  #if TESTING
    @TaskLocal static var recoveryWindowForTesting = DiscError.reconnectWindow
    private let recoveryWindow = DiscAccess.recoveryWindowForTesting
  #else
    private let recoveryWindow = DiscError.reconnectWindow
  #endif
  private let delegated: Bool
  /// 代读只在 MoviePilot 配置的本地媒体库内进行，查找目标由当前账号的条目提供。
  private let libraries: Set<DiscPath>
  private var libraryNames = [DiscPath: String]()
  private var libraryLayout = [DiscLibrary]()
  private let metadata: CoalescingCache<DiscMetadataKey, Data>
  let target: VerifiedPlaybackTarget
  let settings: DiscSettings

  init(api: APIService, owner: APIService, target: VerifiedPlaybackTarget,
    proxy: AdminSessionProxy?, libraries: Set<DiscPath> = [], settings: DiscSettings,
    verify: @escaping @MainActor () throws -> Void) {
    self.api = api
    self.owner = owner
    self.target = target
    self.libraries = libraries
    self.settings = settings
    delegated = proxy != nil
    let scope = target.scope
    metadata = scope.discMetadata
    let connection = target.connection
    let playbackProxy = proxy ?? (connection.delegatedAuthorization != nil ? owner.adminSessionProxy : nil)
    let requiresProxy = playbackProxy != nil
    let reader = api.discAccount
    authorization = { [weak api, weak playbackProxy] in
      guard let api else { return .revoked }
      let proxyState = requiresProxy ? playbackProxy?.discAuthorization ?? .revoked : .valid
      let storage = api.discAuthorization
      if proxyState == .revoked || storage == .revoked { return .revoked }
      return proxyState == .waiting || storage == .waiting ? .waiting : .valid
    }
    checkOwner = { [weak api] in
      try target.scope.check()
      if let reader, reader != api?.discAccount { throw DiscError.scope }
      try target.connection.validateForReading()
      try verify()
    }
    for service in api === owner ? [api] : [api, owner] {
      service.sessionInvalidationPublisher(for: service.sessionSnapshot())
        .sink { [weak self] _ in self?.revoke() }.store(in: &subscriptions)
      service.automaticWriteConditionsChanged
        .sink { [weak self] in self?.authorizationChanged() }.store(in: &subscriptions)
    }
    api.accountData.changes(for: [.bluRaySettings]).sink { [weak self] _ in
      self?.revoke()
    }.store(in: &subscriptions)
    playbackProxy?.changes.sink { [weak self] _ in
      self?.authorizationChanged()
    }.store(in: &subscriptions)
    if let mp = connection as? MoviePilotServerConnection {
      scope.removedDestinations.sink { [weak self, destination = mp.client.server.destination] removed in
        if removed.contains(where: { $0.destination == destination }) { self?.revoke() }
      }.store(in: &subscriptions)
      scope.binding(for: mp.client.server).$loss.sink { [weak self] loss in
        if loss != nil { self?.revoke() }
      }.store(in: &subscriptions)
    }
    authorizationChanged()
  }

  nonisolated deinit { recoveryTimer?.cancel(); lifetime.revoke() }

  private func revoke() {
    recoveryTimer?.cancel()
    recoveryTimer = nil
    lifetime.revoke()
    renewal?.complete(with: .failure(DiscError.scope))
    renewal = nil
  }

  /// 等待同一登录的状态变化，跨越 AuthRecovery 的多轮退避。所有片段共享一次等待和截止时间。
  private func authorizationChanged() {
    guard lifetime.valid else { return }
    switch authorization() {
    case .valid:
      guard let renewal else { return }
      recoveryTimer?.cancel()
      recoveryTimer = nil
      self.renewal = nil
      lifetime.suspendDelivery(false)
      renewal.complete(with: .success(()))
    case .waiting:
      lastVideoCheck = nil
      guard renewal == nil else { return }
      lifetime.suspendDelivery(true)
      renewal = SharedResult<Void>()
      recoveryTimer = Task { [weak self, recoveryWindow] in
        do { try await Task.sleep(for: recoveryWindow) } catch { return }
        self?.revoke()
      }
    case .revoked:
      revoke()
    }
  }

  func mountLibraries() async throws -> Set<DiscPath> {
    if delegated { return libraries }
    return try await Set(nfoLibraries())
  }

  func label(for root: DiscPath) -> String? {
    guard !delegated else { return nil }
    return libraryNames.filter { root.inside($0.key) }
      .max { $0.key.value.utf8.count < $1.key.value.utf8.count }?.value
  }

  func inspectMount(_ root: DiscPath, target: VerifiedPlaybackTarget, libraries roots: Set<DiscPath>,
    loaded: MoviePilotDiscDirectoryLoader? = nil) async throws -> DiscNFOFinder.Evidence {
    guard roots.contains(where: { root.inside($0) }) || (!delegated && loaded?.root == root) else { return .rejected }
    return try await nfoFinder(for: target).inspect(root, libraries: Array(roots), loaded: loaded)
  }

  func episodeLoader(at root: DiscPath, target: VerifiedPlaybackTarget, in roots: Set<DiscPath>, selected: Bool = true) async throws -> MoviePilotDiscDirectoryLoader? {
    let folders = root.episodeFolders(in: Array(roots))
    guard !folders.isEmpty, target.item.kind == .episode else { return nil }
    let path = target.version.episodeDiscPath
    let exact = try path.map { try settings.mapped($0, server: target.connection.serverName) } == root
    guard exact || target.work != nil else { return nil }
    let top = try await openingChildren(root, selected: selected)
    guard top["bdmv"]?.type == "dir" else { return nil }
    if let season = target.work?.season {
      guard try await nfoFinder(for: target).checkEpisode(folders, season: season, top: top, auxiliary: exact)
      else { return nil }
    }
    try await checkAuthorization()
    return try await MoviePilotDiscDirectoryLoader.locate(root, access: self, top: top, selected: selected)
  }

  func allows(_ root: DiscPath) -> Bool {
    !delegated || libraries.contains(where: { root.inside($0) })
  }

  /// 选盘、重试和读取共用本次授权的恢复窗口。恢复后仍要核实连接和读盘账号。
  func checkAuthorization() async throws {
    while let renewal { try await renewal.wait().get() }
    try validateAuthorization()
  }

  private func validateAuthorization() throws {
    try checkOwner()
    guard lifetime.valid, authorization() == .valid else { throw DiscError.scope }
  }

  private func checked(_ path: String, listingRoot: Bool = false) async throws -> APIService {
    try await checkAuthorization()
    return try service(for: path, listingRoot: listingRoot)
  }

  private func currentService(_ path: String) throws -> APIService {
    try validateAuthorization()
    return try service(for: path)
  }

  private func service(for path: String, listingRoot: Bool = false) throws -> APIService {
    guard let api, let value = DiscPath(path),
      allows(value) || (listingRoot && libraries.contains(value))
    else { throw DiscError.scope }
    return api
  }

  private func list(_ file: DiscFileItem) async throws -> [DiscFileItem] {
    let service = try await checked(file.path, listingRoot: file.type == "dir")
    let result = try await service.localStorageItems(file, verified: delegated, continuing: true)
    _ = try await checked(file.path, listingRoot: file.type == "dir")
    return result
  }

  /// 只为已经选定或精确命中的盘等待网络恢复，枚举候选路径时不逐个等待。
  fileprivate func openingChildren(_ path: DiscPath, selected: Bool) async throws -> [String: DiscFileItem] {
    if !selected { return try await children(path) }
    return try await DiscError.readingDisc { try await children(path) }
  }

  func children(_ path: DiscPath) async throws -> [String: DiscFileItem] {
    let files = try await list(.directory(path))
    return try await Self.validatedListing(files, in: path)
  }

  @concurrent private static func validatedListing(_ files: [DiscFileItem], in path: DiscPath) async throws -> [String: DiscFileItem] {
    try Task.checkCancellation()
    return try children(files, in: path)
  }

  nonisolated static func children(_ files: [DiscFileItem], in path: DiscPath) throws -> [String: DiscFileItem] {
    var result = [String: DiscFileItem]()
    for file in files {
      let key = file.name.lowercased()
      guard file.storage == "local", ["file", "dir"].contains(file.type), let expected = path.child(file.name),
        DiscPath(file.path) == expected, result.updateValue(file, forKey: key) == nil else { throw DiscError.malformed }
    }
    return result
  }

  func nfoLibraries() async throws -> [DiscPath] {
    try await checkAuthorization()
    guard let api else { throw DiscError.scope }
    let configured = try await api.discLibraries(continuing: true)
    try await checkAuthorization()
    libraryLayout = configured
    let roots = configured.compactMap(\.root)
    for library in configured {
      if let root = library.root, let name = library.name?.nilIfBlank,
        !name.contains("/"), !name.contains("\\") { libraryNames[root] = name }
    }
    return roots.filter { !delegated || libraries.contains($0) }
  }

  func nfoFinder(for target: VerifiedPlaybackTarget) -> DiscNFOFinder {
    let item = target.item
    let work = target.work
    // 单集的首播日期不代表整剧首播年份。
    let year = if let work { work.year } else { item.discMetadata.year ?? item.premiereDate.map { String($0.prefix(4)) } }
    let query = DiscNFOQuery(ids: work?.ids ?? target.ids,
      titles: Set(work?.titles ?? [item.name, item.discMetadata.originalTitle].compactMap { $0?.nilIfBlank }),
      year: year,
      additionalIDs: target.additionalIDs, season: work?.season)
    return DiscNFOFinder(query: query, layout: libraryLayout, children: { try await self.children($0) }) { file in
      guard file.isReadable, file.name.lowercased().hasSuffix(".nfo"), let size = file.size,
        size <= LocalNFO.limit, let path = DiscPath(file.path) else { throw DiscError.malformed }
      try await self.confirmLibrary(path)
      return try await self.download(file)
    }
  }

  func confirmNFO(_ anchor: DiscNFOAnchor?, root: DiscPath, target: VerifiedPlaybackTarget) async throws {
    guard let anchor else { return }
    if anchor == .mount || anchor == .identifiedMount || anchor == .history {
      let evidence = try await inspectMount(root, target: target, libraries: mountLibraries())
      guard evidence == .identified || (anchor != .identifiedMount && evidence == .unmarked) else { throw DiscError.changed }
      return
    }
    let roots = try await nfoLibraries()
    guard try await nfoFinder(for: target).confirm(root, anchor: anchor, libraries: roots) else { throw DiscError.changed }
  }

  func confirmLibrary(_ path: DiscPath) async throws {
    let service = try await checked(path.value)
    guard delegated else { return }
    let roots = try await service.discLibraries(continuing: true).compactMap(\.root)
    guard roots.contains(where: { libraries.contains($0) && path.inside($0) }) else {
      revoke()
      throw DiscError.scope
    }
    _ = try await checked(path.value)
  }

  private func confirmFile(_ file: DiscFileItem) async throws {
    let fresh = try await list(file)
    guard fresh.count == 1, fresh[0].sameFile(as: file) else { throw DiscError.changed }
  }

  /// 只复用刚从授权目录重新列出的同一版本。代读仍逐文件通过服务端的真实路径检查。
  func readMetadata(_ file: DiscFileItem) async throws -> Data {
    func read() async throws -> Data {
      try await DiscError.readingDisc { try await download(file) }
    }
    let service = try await checked(file.path)
    guard let key = DiscMetadataKey(file, reader: service.sessionSnapshot()) else { return try await read() }
    if delegated {
      // 代读命中缓存也要重新验证文件。未命中时下载路径已经执行相同检查。
      if let cached = metadata.cachedValue(for: key) {
        try await confirmFile(file)
        try Task.checkCancellation()
        return cached
      }
    }
    return try await metadata.value(for: key, validate: {
      try Task.checkCancellation()
      _ = try self.currentService(file.path)
    }) { try await read() }
  }

  func download(_ file: DiscFileItem, video: MPStorageTransfer.Video? = nil) async throws -> Data {
    guard file.isReadable, let path = DiscPath(file.path) else { throw DiscError.malformed }
    if let video {
      guard let size = file.size, (0..<size).contains(video.start) else { throw DiscError.range }
      if video.start > 0, video.revision.ifRange == nil, file.modify_time_ns == nil && file.modify_time == nil {
        throw DiscError.changed
      }
    }
    let service = try await checked(file.path)
    do {
      let result = try await service.readDiscFile(file, video: video) { renewed in
        guard let owner = self.owner else { throw DiscError.scope }
        let member = owner.session.credentialID
        let reader = service.session.credentialID
        if let video, !renewed, self.lastVideoCheck?.permits(file, video: video, owner: member, reader: reader) == true {
          _ = try self.currentService(file.path)
          return
        }
        if video != nil { self.lastVideoCheck = nil }
        if renewed || video != nil { try await self.confirmLibrary(path) }
        if renewed || self.delegated || video != nil || file.name.lowercased().hasSuffix(".nfo") { try await self.confirmFile(file) }
        _ = try await self.checked(file.path)
        if let video, owner.session.credentialID == member, service.session.credentialID == reader {
          self.lastVideoCheck = VideoCheck(file: file, revision: video.revision, owner: member, reader: reader, time: .now)
        }
      }
      _ = try await checked(file.path)
      return result
    } catch let DiscError.http(code) where [404, 416, 500].contains(code) {
      // 仅复核，不按另一个偏移重发或换版。原来的 HTTP 状态留给播放器。
      do { try await confirmFile(file) }
      catch is CancellationError { throw CancellationError() }
      catch { throw DiscError.fileMismatch(code) }
      throw DiscError.http(code)
    }
  }
}

nonisolated struct DiscEntry: Sendable {
  let file: DiscFileItem
  let revision = DiscRevision()
  var bytes: Data?
  var evidence: DiscClipEvidence?
}

nonisolated struct DiscSnapshot: Sendable {
  let files: [String: DiscEntry]
  let lifetime: DiscLifetime
  let open: @MainActor @Sendable (DiscFileItem, MPStorageTransfer.Video) async throws -> Void

  var incompletePlaylists = false
  let measurements = DiscClipMeasurements()
}

struct MoviePilotDiscDirectoryLoader {
  let access: DiscAccess
  let root: DiscPath
  let directory: DiscPath
  let top: [String: DiscFileItem]
  let layout: [String: DiscFileItem]

  static func validLayout(_ layout: [String: DiscFileItem]) -> Bool {
    layout["index.bdmv"]?.isReadable == true && layout["movieobject.bdmv"]?.isReadable == true
      && ["playlist", "clipinf", "stream"].allSatisfy { layout[$0]?.type == "dir" }
  }

  static func locate(_ root: DiscPath, access: DiscAccess, top supplied: [String: DiscFileItem]? = nil,
    selected: Bool = true) async throws -> Self? {
    guard access.allows(root) else { return nil }
    let top = if let supplied { supplied } else { try await access.openingChildren(root, selected: selected) }
    guard let folder = top["bdmv"], folder.type == "dir", let directory = DiscPath(folder.path) else { return nil }
    let layout = try await access.openingChildren(directory, selected: selected)
    guard validLayout(layout) else { return nil }
    return Self(access: access, root: root, directory: directory, top: top, layout: layout)
  }

  private func contents(_ folder: String, suffix: String) async throws -> [String: DiscEntry] {
    guard let name = layout[folder]?.name, let path = directory.child(name) else { throw DiscError.malformed }
    var entries = [String: DiscEntry]()
    let children = try await DiscError.readingDisc { try await access.children(path) }
    for (key, file) in children where file.type == "file" && key.hasSuffix(suffix) {
      entries["bdmv/\(folder)/\(key)"] = DiscEntry(file: file)
    }
    guard folder == "clipinf" || !entries.isEmpty else { throw DiscError.malformed }
    return entries
  }

  @concurrent private static func index(_ metadata: [String: DiscEntry], streams: [String: DiscEntry]) async -> [String: DiscEntry] {
    var entries = metadata.merging(streams) { first, _ in first }
    for (key, entry) in metadata where key.hasSuffix(".clpi") {
      if Task.isCancelled { break }
      let clip = entry.file.name.dropLast(5).lowercased()
      guard let size = streams["bdmv/stream/\(clip).m2ts"]?.file.size, let data = entry.bytes else { continue }
      entries[key]?.evidence = DiscClipEvidence(data, size: size)
    }
    return entries
  }

  func load() async throws -> DiscSnapshot {
    try await DiscError.readingDisc { try await access.confirmLibrary(root) }
    async let playlists = contents("playlist", suffix: ".mpls")
    async let clips = contents("clipinf", suffix: ".clpi")
    async let streams = contents("stream", suffix: ".m2ts")
    let (lists, infos, videos) = try await (playlists, clips, streams)
    guard lists.count <= 1500, infos.count <= 1500 else { throw DiscError.budget }
    var entries = lists.merging(infos) { first, _ in first }
    for marker in ["index.bdmv", "movieobject.bdmv"] {
      guard let file = layout[marker] else { throw DiscError.malformed }
      entries["bdmv/" + marker] = DiscEntry(file: file)
    }
    var total: Int64 = 0
    let metadata = entries.filter { $0.value.file.isReadable }
    for entry in metadata.values {
      guard let count = entry.file.size, count <= DiscFileItem.metadataLimit else { throw DiscError.budget }
      total += count
    }
    guard total <= 32 * 1024 * 1024 else { throw DiscError.budget }
    let access = access
    try await withThrowingTaskGroup(of: (String, Data).self) { group in
      var pending = 0
      for (key, entry) in metadata {
        try Task.checkCancellation()
        if pending == 6, let (key, bytes) = try await group.next() {
          entries[key]?.bytes = bytes
          pending -= 1
        }
        group.addTask {
          (key, try await access.readMetadata(entry.file))
        }
        pending += 1
      }
      for try await (key, bytes) in group { entries[key]?.bytes = bytes }
    }
    let incomplete = lists.keys.contains { entries[$0]?.bytes?.isEmpty != false }
    entries = entries.filter { $0.value.bytes?.isEmpty == false }
    guard lists.keys.contains(where: { entries[$0] != nil }) else { throw DiscError.interrupted }
    guard entries["bdmv/index.bdmv"]?.bytes?.starts(with: "INDX".utf8) == true,
      entries["bdmv/movieobject.bdmv"]?.bytes?.starts(with: "MOBJ".utf8) == true,
      videos.values.contains(where: { $0.file.isReadable }) else { throw DiscError.malformed }
    try Task.checkCancellation()
    let prepared = await Self.index(entries, streams: videos)
    try Task.checkCancellation()
    return DiscSnapshot(files: prepared, lifetime: access.lifetime, open: { file, video in
      guard let listed = videos["bdmv/stream/" + file.name.lowercased()], listed.file.sameFile(as: file)
      else { throw DiscError.scope }
      _ = try await access.download(file, video: video)
    }, incompletePlaylists: incomplete)
  }
}

nonisolated final class MoviePilotDiscDirectoryReader: DiscDirectoryReader, @unchecked Sendable {
  private let snapshot: DiscSnapshot
  let failure = DiscReadFailure()
  private let lock = NSLock()
  private let opened = NSHashTable<MPStorageRangeReader>.weakObjects()
  private var closed = false
  let preferredPlaylist: String? = nil
  let discFiles: [(path: String, size: Int64)]

  init(_ snapshot: DiscSnapshot) {
    self.snapshot = snapshot
    discFiles = snapshot.files.compactMap { path, entry -> (path: String, size: Int64)? in
      guard entry.file.isReadable, let size = entry.file.size else { return nil }
      return (path, size)
    }.sorted { $0.path < $1.path }
  }

  func openDiscFile(_ path: String) -> IOReader? {
    lock.withLock {
      guard !closed, snapshot.lifetime.valid, failure.error == nil, let entry = snapshot.files[path.lowercased()], entry.file.isReadable,
        let size = entry.file.size else { return nil }
      if let bytes = entry.bytes { return DiscMetadataReader(bytes) }
      guard path.lowercased().hasPrefix("bdmv/stream/") else { return nil }
      let reader = MPStorageRangeReader(size: size, revision: entry.revision, lifetime: snapshot.lifetime,
        failure: failure) { [snapshot] video in try await snapshot.open(entry.file, video) }
      opened.add(reader)
      return reader
    }
  }

  func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 { -1 }
  func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
  func makeIndependentReader() -> IOReader? {
    lock.withLock { closed || !snapshot.lifetime.valid ? nil : MoviePilotDiscDirectoryReader(snapshot) }
  }
  func cancel() { lock.withLock { opened.allObjects }.forEach { $0.cancel() } }
  func close() {
    lock.withLock { closed = true; return opened.allObjects }.forEach { $0.close() }
  }
}

private nonisolated final class DiscMetadataReader: IOReader, @unchecked Sendable {
  private let bytes: Data
  private let lock = NSLock()
  private var position = 0
  private var closed = false
  init(_ bytes: Data) { self.bytes = bytes }
  func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
    lock.withLock {
      guard !closed, let buffer, size > 0 else { return -1 }
      let count = min(Int(size), bytes.count - position)
      bytes.copyBytes(to: buffer, from: position..<(position + count))
      position += count
      return Int32(count)
    }
  }
  func seek(offset: Int64, whence: Int32) -> Int64 {
    lock.withLock {
      if whence & ~0x20000 == 0x10000 { return Int64(bytes.count) }
      guard !closed, let next = DiscSeek.target(offset, whence, position: Int64(position), size: Int64(bytes.count))
      else { return -1 }
      position = Int(next)
      return next
    }
  }
  func close() { lock.withLock { closed = true } }
}
