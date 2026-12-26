import CryptoKit
import Darwin
import Foundation

nonisolated enum TopShelfSharedStoreError: Error, Equatable {
  case unsupportedSchema
  case invalidImagePath
}

nonisolated struct TopShelfSharedStore: @unchecked Sendable {
  static func appGroupIdentifier(in bundle: Bundle = .main) -> String? {
    TopShelfAppGroup.identifier(in: bundle)
  }

  typealias DataWriter = @Sendable (Data, URL) throws -> Void

  private let containerURL: URL
  private let writeData: DataWriter
  private let persistentDefaults: UserDefaults?
  private static let recoveryKey = "TopShelfRecoveryState"

  init(
    containerURL: URL,
    persistentDefaults: UserDefaults? = nil,
    writeData: @escaping DataWriter = { data, url in
      try data.write(to: url, options: .atomic)
    }
  ) {
    self.containerURL = containerURL.standardizedFileURL
    self.writeData = writeData
    self.persistentDefaults = persistentDefaults
  }

  static func appGroupStore(
    fileManager: FileManager = .default, bundle: Bundle = .main
  ) -> TopShelfSharedStore? {
    try? openAppGroupStore(fileManager: fileManager, bundle: bundle)
  }

  /// 没有可用的共享组时不启用主屏。已配置的共享组暂时打不开时，账号清理必须能重试。
  static func openAppGroupStore(
    fileManager: FileManager = .default, bundle: Bundle = .main
  ) throws -> TopShelfSharedStore? {
    guard let id = appGroupIdentifier(in: bundle) else { return nil }
    guard let containerURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: id),
      let defaults = UserDefaults(suiteName: id)
    else { throw CocoaError(.fileReadUnknown) }
    return TopShelfSharedStore(containerURL: containerURL, persistentDefaults: defaults)
  }

  var stateFileURL: URL {
    storageRootURL.appendingPathComponent("state.json", isDirectory: false)
  }

  fileprivate var storageRootURL: URL {
    containerURL.appendingPathComponent("Library/Caches/TopShelf", isDirectory: true)
  }

  private var imageRootURL: URL {
    storageRootURL.appendingPathComponent("images", isDirectory: true)
  }

  func loadState() throws -> TopShelfSharedState? {
    guard FileManager.default.fileExists(atPath: stateFileURL.path) else { return try recoveryState() }
    return try decodeState(Data(contentsOf: stateFileURL))
  }

  private func recoveryState() throws -> TopShelfSharedState? {
    guard let data = persistentDefaults?.data(forKey: Self.recoveryKey) else { return nil }
    return try decodeState(data)
  }

  private func decodeState(_ data: Data) throws -> TopShelfSharedState {
    let state = try JSONDecoder().decode(TopShelfSharedState.self, from: data)
    guard state.schemaVersion == 1 || state.schemaVersion == TopShelfSharedState.currentSchemaVersion else {
      throw TopShelfSharedStoreError.unsupportedSchema
    }
    return state
  }

  func saveState(_ state: TopShelfSharedState) throws {
    try withPublicationLock { try writeState(state) }
  }

  private func writeState(_ state: TopShelfSharedState) throws {
    try ensureStorageRoot()
    if let persistentDefaults {
      var recovery = state
      recovery.snapshot = nil
      recovery.previousSnapshot = nil
      persistentDefaults.set(try JSONEncoder().encode(recovery), forKey: Self.recoveryKey)
    }
    try writeData(JSONEncoder().encode(state), stateFileURL)
  }

  fileprivate func withPublicationLock<T>(_ body: () throws -> T) throws -> T {
    try ensureStorageRoot()
    let fd = open(
      storageRootURL.appendingPathComponent("publication.lock").path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { flock(fd, LOCK_UN) }
    return try body()
  }

  /// App 和扩展共享同一发布边界；改选、登出或另一轮发布后，旧请求不能写回。
  func publish(_ snapshot: TopShelfSnapshot, replacing expected: TopShelfSharedState) throws {
    try withPublicationLock {
      try publishLocked(snapshot, replacing: expected)
    }
  }

  fileprivate func publishLocked(
    _ snapshot: TopShelfSnapshot, replacing expected: TopShelfSharedState
  ) throws {
    try Task.checkCancellation()
    guard var current = try loadState(), current == expected else { throw CancellationError() }
    let previouslyProtected = protectedResourcePaths(in: current)
    if current.schemaVersion == 1 {
      current.activeSessionID = snapshot.sessionID
      current.refreshConfiguration = nil
      current.previousSnapshot = nil
    } else {
      current.previousSnapshot = current.snapshot
    }
    current.schemaVersion = TopShelfSharedState.currentSchemaVersion
    current.snapshot = snapshot
    let retired = previouslyProtected.subtracting(protectedResourcePaths(in: current))
    let now = Date()
    for path in retired {
      let url = storageRootURL.appendingPathComponent(path)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      // 先延长保留时间再切换快照；发布失败至多延迟回收，不会提前删除旧批次。
      try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    }
    try writeState(current)
  }

  func setRefreshConfiguration(_ configuration: TopShelfRefreshConfiguration?) throws {
    try withPublicationLock {
      guard var state = try loadState() else { return }
      if let configuration {
        guard state.activeSessionID == configuration.sessionID, state.selection != nil else {
          return
        }
      }
      guard state.refreshConfiguration != configuration else { return }
      state.refreshConfiguration = configuration
      state.refreshRevision = UUID()
      try writeState(state)
    }
  }

  /// 选择是下一批的来源；同账号已发布的内容保留到新批次就绪。
  func setSelection(_ selection: TopShelfSelection, sessionID: String) throws {
    try withPublicationLock {
      guard let state = try loadState(), state.activeSessionID == sessionID else {
        throw CancellationError()
      }
      try writeState(
        TopShelfSharedState(
          schemaVersion: state.schemaVersion, activeSessionID: sessionID,
          selection: selection, snapshot: state.snapshot,
          refreshConfiguration: state.refreshConfiguration, previousSnapshot: state.previousSnapshot, refreshRevision: state.refreshRevision
        ))
    }
  }

  /// 会话切换、登出、撤权或关闭展示时先把旧状态移出发布路径。
  /// 即使随后 disabled state 写失败，扩展也无法再读取旧快照。
  @discardableResult
  func clearAccount(_ key: String?, imageNamespace: String) throws -> Bool {
    func revoke(_ id: String) throws {
      guard TopShelfCredentials.delete(id) else { throw CocoaError(.fileWriteUnknown) }
    }
    return try withPublicationLock {
      let published: TopShelfSharedState?
      do {
        published = try loadState()
      } catch {
        // 缓存损坏时扩展仍可能在缓存清空后用备用配置刷新，核对备用记录后再撤回。
        guard let recovery = try? recoveryState() else {
          TopShelfCredentials.delete(imageNamespace)
          throw error
        }
        published = recovery
      }
      guard let state = published else {
        try revoke(imageNamespace)
        return false
      }
      let publishedKey = state.snapshot?.refreshConfiguration?.accountKey ?? state.refreshConfiguration?.accountKey
      guard state.activeSessionID == imageNamespace else {
        try revoke(imageNamespace)
        return false
      }
      if let publishedKey, key != publishedKey { return false }
      if let id = state.activeSessionID { try revoke(id) }
      try invalidateState(.disabled(selection: nil))
      return true
    }
  }

  func invalidatePublishedState(_ disabledState: TopShelfSharedState) throws {
    try withPublicationLock { try invalidateState(disabledState) }
  }

  private func invalidateState(_ disabledState: TopShelfSharedState) throws {
    if let persistentDefaults {
      persistentDefaults.removeObject(forKey: Self.recoveryKey)
    }
    try ensureStorageRoot()
    let fileManager = FileManager.default
    var revokedURL: URL?

    if fileManager.fileExists(atPath: stateFileURL.path) {
      let quarantine = storageRootURL.appendingPathComponent(
        ".revoked-\(UUID().uuidString).json",
        isDirectory: false
      )
      do {
        try fileManager.moveItem(at: stateFileURL, to: quarantine)
        revokedURL = quarantine
      } catch {
        // rename 失败时再尝试删除；两者都失败则不能声称已 fail-closed。
        try fileManager.removeItem(at: stateFileURL)
      }
    }

    do {
      try writeState(disabledState)
      if let revokedURL {
        try? fileManager.removeItem(at: revokedURL)
      }
    } catch {
      // 不恢复 quarantine：canonical 路径保持不存在才是失败时的安全状态。
      throw error
    }
  }

  func imageURL(relativePath: String) -> URL? {
    guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
    let candidate = storageRootURL.appendingPathComponent(relativePath).standardizedFileURL
    let rootPath = imageRootURL.standardizedFileURL.path
    guard candidate.path.hasPrefix(rootPath + "/") else { return nil }
    return candidate
  }

  /// 图片都还在，才算能展示的一批。
  func hasPreparedResources(for snapshot: TopShelfSnapshot) -> Bool {
    !snapshot.items.isEmpty && snapshot.items.allSatisfy { cardImageURL(for: $0) != nil }
  }

  /// 没过期、设置和账号都没变、图片齐全时不必再联网取一遍。
  func isFresh(_ state: TopShelfSharedState?, configuration: TopShelfRefreshConfiguration, at date: Date) -> Bool {
    guard let state, state.schemaVersion == TopShelfSharedState.currentSchemaVersion,
      let snapshot = state.snapshot, snapshot.sessionID == state.activeSessionID,
      snapshot.selection == state.selection, snapshot.refreshConfiguration == configuration
    else { return false }
    return snapshot.isFresh(at: date) && hasPreparedResources(for: snapshot)
  }

  func presentation(at date: Date) -> TopShelfPresentation? {
    guard let state = try? loadState(), state.schemaVersion == TopShelfSharedState.currentSchemaVersion,
      let activeSessionID = state.activeSessionID,
      state.selection != nil,
      let snapshot = state.snapshot,
      snapshot.sessionID == activeSessionID,
      !snapshot.items.isEmpty
    else { return nil }

    var items: [TopShelfPresentationItem] = []
    items.reserveCapacity(snapshot.items.count)
    for item in snapshot.items.prefix(TopShelfSnapshot.maximumItems) {
      let identifier = item.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
      let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !identifier.isEmpty, !title.isEmpty,
        let imageURL = cardImageURL(for: item),
        TopShelfDeepLink.payload(from: item.displayURL) != nil
      else { continue }
      items.append(
        TopShelfPresentationItem(
          identifier: identifier,
          title: title,
          imageURL: imageURL,
          displayURL: item.displayURL
        )
      )
    }
    return items.isEmpty ? nil : TopShelfPresentation(title: snapshot.selection.title, items: items)
  }

  private func cardImageURL(for item: TopShelfSnapshotItem) -> URL? {
    guard let url = imageURL(relativePath: item.imageRelativePath),
      FileManager.default.fileExists(atPath: url.path)
    else { return nil }
    return url
  }

  /// 打开卡片时先用它在主屏上的那张图垫着。只在已发布的批次里找，深链不能自行指定文件。
  func cardImageURL(for payload: TopShelfRoutePayload) -> URL? {
    guard let identifier = payload.cardIdentifier, let state = try? loadState() else { return nil }
    return [state.snapshot, state.previousSnapshot].compactMap { $0 }
      .flatMap(\.items).first { $0.identifier == identifier }
      .flatMap { cardImageURL(for: $0) }
  }

  func writeImage(_ resource: TopShelfImageResource, cacheKey: String) throws -> String {
    let ext = resource.fileExtension.lowercased()
    guard !ext.isEmpty, ext.count <= 8,
      ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
    else { throw TopShelfSharedStoreError.invalidImagePath }

    try FileManager.default.createDirectory(
      at: imageRootURL,
      withIntermediateDirectories: true
    )
    let digest = SHA256.hash(data: Data(cacheKey.utf8) + resource.data)
      .map { String(format: "%02x", $0) }
      .joined()
    let fileName = "\(digest).\(ext)"
    let target = imageRootURL.appendingPathComponent(fileName, isDirectory: false)
    try resource.data.write(to: target, options: .atomic)
    return "images/\(fileName)"
  }

  private func protectedResourcePaths(in state: TopShelfSharedState) -> Set<String> {
    Set([state.snapshot, state.previousSnapshot].compactMap { $0 }.flatMap(\.items).map(\.imageRelativePath))
  }

  fileprivate var preparationRootURL: URL {
    storageRootURL.appendingPathComponent("preparations", isDirectory: true)
  }

  func beginResourcePreparation() throws -> TopShelfResourcePreparation {
    try withPublicationLock {
      try? pruneResourcesLocked(
        keepingRelativePaths: [], now: Date(), gracePeriod: TopShelfSnapshot.imageCleanupGracePeriod
      )
      return try TopShelfResourcePreparation(store: self)
    }
  }

  func pruneResources(
    keepingRelativePaths: Set<String>, now: Date, gracePeriod: TimeInterval
  ) throws {
    try withPublicationLock {
      try pruneResourcesLocked(
        keepingRelativePaths: keepingRelativePaths, now: now, gracePeriod: gracePeriod)
    }
  }

  /// 写入、发布和回收共用跨进程锁；引用集合必须从锁内的最新状态读取。
  fileprivate func pruneResourcesLocked(
    keepingRelativePaths: Set<String>, now: Date, gracePeriod: TimeInterval,
    excludingPreparation: URL? = nil
  ) throws {
    let fileManager = FileManager.default
    let state = try loadState()
    var retained = keepingRelativePaths.union(state.map(protectedResourcePaths) ?? [])
    var abandoned: [URL] = []
    if fileManager.fileExists(atPath: preparationRootURL.path) {
      for directory in try fileManager.contentsOfDirectory(
        at: preparationRootURL, includingPropertiesForKeys: [.isDirectoryKey])
      {
        guard directory != excludingPreparation,
          try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else { continue }
        let manifest = directory.appendingPathComponent("resources.json")
        if try TopShelfResourcePreparation.isCurrent(manifest, at: now) {
          let paths = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: manifest))
          retained.formUnion(paths)
        } else {
          abandoned.append(directory)
        }
      }
    }

    var resources: [(url: URL, path: String, modifiedAt: Date)] = []
    // 旧版本留下的 details 和 cards 已没有代码读取，随图片一起过期清理。
    let roots = ["images", "details", "cards"].map { storageRootURL.appendingPathComponent($0, isDirectory: true) }
    for root in roots {
      guard fileManager.fileExists(atPath: root.path) else { continue }
      for file in try fileManager.contentsOfDirectory(
        at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
        options: [.skipsHiddenFiles])
      {
        let values = try file.resourceValues(forKeys: [
          .contentModificationDateKey,
          .isRegularFileKey,
        ])
        guard values.isRegularFile == true else { continue }
        let path = "\(root.lastPathComponent)/\(file.lastPathComponent)"
        let modifiedAt = values.contentModificationDate ?? .distantPast
        resources.append((file, path, modifiedAt))
      }
    }
    for resource in resources where !retained.contains(resource.path) {
      guard now.timeIntervalSince(resource.modifiedAt) >= gracePeriod else { continue }
      try fileManager.removeItem(at: resource.url)
    }
    for directory in abandoned { try fileManager.removeItem(at: directory) }
  }

  private func ensureStorageRoot() throws {
    try FileManager.default.createDirectory(
      at: storageRootURL,
      withIntermediateDirectories: true
    )
  }
}

/// 准备清单在每次写入时续期；过期后禁止继续写入或发布，网络等待期间不持文件锁。
nonisolated final class TopShelfResourcePreparation: @unchecked Sendable {
  private static let maximumIdleInterval: TimeInterval = 24 * 60 * 60
  private let store: TopShelfSharedStore
  private let directory: URL
  private let lock = NSLock()
  private var finished = false
  private var paths: Set<String> = []
  private var missingImagePaths: Set<String> = []

  private var manifestURL: URL { directory.appendingPathComponent("resources.json") }

  fileprivate static func isCurrent(_ manifest: URL, at date: Date) throws -> Bool {
    guard FileManager.default.fileExists(atPath: manifest.path) else { return false }
    let values = try manifest.resourceValues(forKeys: [.contentModificationDateKey])
    guard let modifiedAt = values.contentModificationDate else { return false }
    return date.timeIntervalSince(modifiedAt) < maximumIdleInterval
  }

  fileprivate init(store: TopShelfSharedStore) throws {
    self.store = store
    directory = store.preparationRootURL.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    do {
      try JSONEncoder().encode(paths).write(to: manifestURL, options: .atomic)
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  deinit { try? finish() }

  func writeImage(_ resource: TopShelfImageResource, cacheKey: String) throws -> String {
    try record { try store.writeImage(resource, cacheKey: cacheKey) }
  }

  /// 在本次准备期间保留图片，复查横图时也能继续用已有海报。
  func retainImage(_ item: TopShelfSnapshotItem) throws -> Bool {
    guard let url = store.imageURL(relativePath: item.imageRelativePath) else { return false }
    return try withCurrentPreparation {
      guard FileManager.default.fileExists(atPath: url.path) else {
        missingImagePaths.insert(item.imageRelativePath)
        return false
      }
      paths.insert(item.imageRelativePath)
      try JSONEncoder().encode(paths).write(to: manifestURL, options: .atomic)
      return true
    }
  }

  private func record(_ write: () throws -> String) throws -> String {
    try withCurrentPreparation {
      let path = try write()
      paths.insert(path)
      try JSONEncoder().encode(paths).write(to: manifestURL, options: .atomic)
      return path
    }
  }

  /// 返回新发布的卡片是否补回了准备期间发现缺失的同名图片。
  @discardableResult
  func publish(_ snapshot: TopShelfSnapshot, replacing expected: TopShelfSharedState) throws -> Bool {
    try withCurrentPreparation {
      let referenced = Set(snapshot.items.map(\.imageRelativePath))
      guard referenced.isSubset(of: paths), referenced.allSatisfy({
        FileManager.default.fileExists(atPath: store.storageRootURL.appendingPathComponent($0).path)
      }) else { throw CancellationError() }
      try store.publishLocked(snapshot, replacing: expected)
      return !missingImagePaths.isDisjoint(with: referenced)
    }
  }

  private func withCurrentPreparation<T>(_ operation: () throws -> T) throws -> T {
    try lock.withLock {
      guard !finished else { throw CancellationError() }
      return try store.withPublicationLock {
        try Task.checkCancellation()
        guard try Self.isCurrent(manifestURL, at: Date()) else { throw CancellationError() }
        return try operation()
      }
    }
  }

  func finish(now: Date = Date()) throws {
    try lock.withLock {
      guard !finished else { return }
      defer { finished = true }
      try store.withPublicationLock {
        try store.pruneResourcesLocked(
          keepingRelativePaths: [], now: now, gracePeriod: TopShelfSnapshot.imageCleanupGracePeriod,
          excludingPreparation: directory)
        if FileManager.default.fileExists(atPath: directory.path) {
          try FileManager.default.removeItem(at: directory)
        }
      }
    }
  }
}
