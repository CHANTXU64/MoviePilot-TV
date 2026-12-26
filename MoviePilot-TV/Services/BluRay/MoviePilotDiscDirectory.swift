import AetherEngine
import Combine
import Foundation

nonisolated struct DiscFileItem: Codable, Equatable, Sendable {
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

  func sameFile(as other: Self) -> Bool {
    self == other && path.utf8.elementsEqual(other.path.utf8)
  }
}

nonisolated struct DiscLibrary: Decodable, Hashable, Sendable {
  var name: String?
  let library_path: String?
  let library_storage: String?

  var root: DiscPath? { library_storage == "local" ? DiscPath(library_path) : nil }
}

extension APIService {
  var canOfferDiscSearch: Bool {
    if canReadLocalDisc { return true }
    guard backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion),
      let adminSessionProxy else { return false }
    return adminSessionProxy.availability != .absent
  }

  var canReadLocalDisc: Bool {
    (canRequestSuperUserEndpoints && backendVersion.confirmedSupports(InAppPlaybackAvailability.directMinimumVersion))
      || (backendVersion.confirmedSupports("v3.3.5") && accessPolicy.allows(.fileManager))
  }

  func discLibraries() async throws -> [DiscLibrary] {
    guard canRequestSuperUserEndpoints, canReadLocalDisc else { throw DiscError.unavailable }
    let path = try buildEndpoint(path: "/storage/directories", params: ["directory_type": "library", "storage_type": "local"])
    let data = try await bearerRequest(endpoint: path)
    let libraries = try await decodeOrUnwrap([DiscLibrary].self, from: data)
    return libraries.filter { $0.root != nil }
  }
}

/// 生命周期跟随播放目标。用于读盘的服务只能由定位器在核实本人或管理员授权后绑定。
@MainActor
final class DiscAccess {
  nonisolated let lifetime = DiscLifetime()
  private weak var api: APIService?
  private let checkOwner: @MainActor () throws -> Void
  private var subscriptions = Set<AnyCancellable>()
  private let delegated: Bool
  private let shared: Set<DiscPath>
  let settings: DiscSettings

  init(api: APIService, owner: APIService, scope: PlaybackScope, connection: any MediaServerConnection,
    proxy: AdminSessionProxy?, shared: Set<DiscPath>, settings: DiscSettings,
    verify: @escaping @MainActor () throws -> Void) {
    self.api = api
    self.shared = shared
    self.settings = settings
    delegated = proxy != nil
    checkOwner = { [weak scope] in
      guard let scope else { throw DiscError.scope }
      try scope.check()
      try connection.validateForReading()
      try verify()
    }
    for service in [api, owner] {
      service.sessionInvalidationPublisher(for: service.sessionSnapshot())
        .sink { [weak lifetime] _ in lifetime?.revoke() }.store(in: &subscriptions)
    }
    api.accountData.changes(for: [.bluRaySettings]).sink { [weak lifetime] _ in
      lifetime?.revoke()
    }.store(in: &subscriptions)
    proxy?.changes.sink { [weak lifetime] status in
      if status != .ready { lifetime?.revoke() }
    }.store(in: &subscriptions)
    if let mp = connection as? MoviePilotServerConnection {
      scope.removedDestinations.sink { [weak lifetime, destination = mp.client.server.destination] removed in
        if removed.contains(destination) { lifetime?.revoke() }
      }.store(in: &subscriptions)
      scope.binding(for: mp.client.server).$loss.sink { [weak lifetime] loss in
        if loss != nil { lifetime?.revoke() }
      }.store(in: &subscriptions)
    }
  }

  nonisolated deinit { lifetime.revoke() }

  func allows(_ root: DiscPath) -> Bool {
    !delegated || shared.contains(where: { root.inside($0) })
  }

  private func checked(_ path: String) throws -> APIService {
    try checkOwner()
    guard lifetime.valid, let api, api.isValid, api.canReadLocalDisc, let value = DiscPath(path), allows(value)
    else { throw DiscError.scope }
    return api
  }

  private func list(_ file: DiscFileItem) async throws -> [DiscFileItem] {
    let service = try checked(file.path)
    let data = try await service.bearerRequest(
      endpoint: delegated ? "/storage/agent/list" : "/storage/list", semantics: .queryPost, body: JSONEncoder().encode(file))
    let result = try await service.decodeOrUnwrap([DiscFileItem].self, from: data)
    _ = try checked(file.path)
    return result
  }

  func children(_ path: DiscPath) async throws -> [String: DiscFileItem] {
    let files = try await list(.directory(path))
    return try Self.children(files, in: path)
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

  func download(_ file: DiscFileItem, video: MPStorageTransfer.Video? = nil) async throws -> Data {
    guard file.isReadable else { throw DiscError.malformed }
    if delegated, video != nil {
      // 下载目录也能通过 agent/list。库根移除后，重开和跨段不能借下载目录继续代读。
      let service = try checked(file.path)
      let roots = try await service.discLibraries().compactMap(\.root)
      guard let path = DiscPath(file.path), roots.contains(where: { shared.contains($0) && path.inside($0) })
      else {
        lifetime.revoke()
        throw DiscError.scope
      }
    }
    // agent/list 校验的是请求对象本身。目录的校验不能代替实际打开的叶子。
    if delegated || (video != nil && video?.revision.ifRange == nil) {
      let fresh = try await list(file)
      guard fresh.count == 1, fresh[0].sameFile(as: file) else { throw DiscError.changed }
      if let video, video.start > 0, video.revision.ifRange == nil,
        file.modify_time_ns == nil && file.modify_time == nil { throw DiscError.changed }
    }
    let api = try checked(file.path)
    let result = try await api.readDiscFile(file, video: video)
    _ = try checked(file.path)
    return result
  }
}

nonisolated struct DiscEntry: Sendable {
  let file: DiscFileItem
  let revision = DiscRevision()
  var bytes: Data?
}

nonisolated struct DiscSnapshot: Sendable {
  let files: [String: DiscEntry]
  let lifetime: DiscLifetime
  let open: @MainActor @Sendable (DiscFileItem, MPStorageTransfer.Video) async throws -> Void

  func validate(_ title: TitleInfo) throws {
    guard !title.clips.isEmpty else { throw DiscError.invalidTitle }
    var intervals = [String: (UInt64, UInt64, Int)]()
    for clip in title.clips {
      let id = clip.clipID.lowercased()
      guard let segment = files["bdmv/stream/\(id).m2ts"], segment.file.isReadable,
        clip.outTicks > clip.inTicks else { throw DiscError.invalidTitle }
      guard files["bdmv/clipinf/\(id).clpi"]?.bytes?.starts(with: "HDMV".utf8) == true else { throw DiscError.cuts }
      // 公开的标题信息没有逐段裁剪结果。同一片段用不同区间时，整段回放会重复内容。
      let interval = (clip.inTicks, clip.outTicks, clip.stcID)
      if let previous = intervals.updateValue(interval, forKey: id), previous != interval { throw DiscError.cuts }
    }
    // 引擎超出不同片段上限后不裁剪。没有足够信息证明裁剪正确时不发布该时间轴。
    guard intervals.count <= 256 else { throw DiscError.cuts }
  }
}

struct MoviePilotDiscDirectoryLoader {
  let access: DiscAccess
  let root: DiscPath
  let directory: DiscPath
  let layout: [String: DiscFileItem]

  static func locate(_ root: DiscPath, access: DiscAccess) async throws -> Self? {
    guard access.allows(root) else { return nil }
    let top = try await access.children(root)
    guard let folder = top["bdmv"], folder.type == "dir", let directory = DiscPath(folder.path) else { return nil }
    let layout = try await access.children(directory)
    guard layout["index.bdmv"]?.isReadable == true, layout["movieobject.bdmv"]?.isReadable == true,
      ["playlist", "clipinf", "stream"].allSatisfy({ layout[$0]?.type == "dir" }) else { return nil }
    return Self(access: access, root: root, directory: directory, layout: layout)
  }

  private func contents(_ folder: String, suffix: String) async throws -> [String: DiscEntry] {
    guard let name = layout[folder]?.name, let path = directory.child(name) else { throw DiscError.malformed }
    var entries = [String: DiscEntry]()
    for (key, file) in try await access.children(path) where file.type == "file" && key.hasSuffix(suffix) {
      entries["bdmv/\(folder)/\(key)"] = DiscEntry(file: file)
    }
    guard !entries.isEmpty else { throw DiscError.malformed }
    return entries
  }

  func load() async throws -> DiscSnapshot {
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
        group.addTask { (key, try await access.download(entry.file)) }
        pending += 1
      }
      for try await (key, bytes) in group { entries[key]?.bytes = bytes }
    }
    guard entries["bdmv/index.bdmv"]?.bytes?.starts(with: "INDX".utf8) == true,
      entries["bdmv/movieobject.bdmv"]?.bytes?.starts(with: "MOBJ".utf8) == true,
      videos.values.contains(where: { $0.file.isReadable }) else { throw DiscError.malformed }
    try Task.checkCancellation()
    return DiscSnapshot(files: entries.merging(videos) { first, _ in first }, lifetime: access.lifetime) { file, video in
      guard let listed = videos["bdmv/stream/" + file.name.lowercased()], listed.file.sameFile(as: file)
      else { throw DiscError.scope }
      _ = try await access.download(file, video: video)
    }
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
      guard !closed, snapshot.lifetime.valid, let entry = snapshot.files[path.lowercased()], entry.file.isReadable,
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
