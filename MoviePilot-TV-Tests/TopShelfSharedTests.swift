import Foundation
import Security
import XCTest

@testable import MoviePilot_TV

private final class AppGroupFileManager: FileManager, @unchecked Sendable {
  let container: URL?
  var requestedGroup: String?

  init(container: URL?) {
    self.container = container
    super.init()
  }

  override func containerURL(forSecurityApplicationGroupIdentifier identifier: String) -> URL? {
    requestedGroup = identifier
    return container
  }
}

final class TopShelfSharedTests: XCTestCase {
  func testConfiguredGroupIsUsedForContainerAndCredentialAccess() throws {
    let identifier = "group.com.example.SharedLibrary.\(UUID().uuidString)"
    let bundle = try configurationBundle(group: identifier)
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let fileManager = AppGroupFileManager(container: fixture.containerURL)

    let store = try XCTUnwrap(TopShelfSharedStore.appGroupStore(fileManager: fileManager, bundle: bundle))
    XCTAssertEqual(fileManager.requestedGroup, identifier)
    XCTAssertTrue(store.stateFileURL.path.hasPrefix(fixture.containerURL.path))
    let query = try XCTUnwrap(TopShelfCredentials.query("session", bundle: bundle))
    XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, identifier)
  }

  func testMissingOrUnexpandedGroupDoesNotOpenAContainerOrDefaultKeychainGroup() throws {
    let invalid: [Any?] = [nil, "", "$(APP_GROUP_IDENTIFIER)", "group.$(APP_BUNDLE_IDENTIFIER)", "group.", "group.invalid value", 42]
    for value in invalid {
      let bundle = try configurationBundle(group: value)
      let fileManager = AppGroupFileManager(container: FileManager.default.temporaryDirectory)
      XCTAssertNil(TopShelfSharedStore.appGroupStore(fileManager: fileManager, bundle: bundle))
      XCTAssertNil(try TopShelfSharedStore.openAppGroupStore(fileManager: fileManager, bundle: bundle))
      XCTAssertNil(fileManager.requestedGroup)
      XCTAssertNil(TopShelfCredentials.query("session", bundle: bundle))
    }
  }

  func testConfiguredButInaccessibleGroupReportsCleanupFailure() throws {
    let identifier = "group.com.example.shared"
    let bundle = try configurationBundle(group: identifier)
    let fileManager = AppGroupFileManager(container: nil)
    XCTAssertThrowsError(try TopShelfSharedStore.openAppGroupStore(fileManager: fileManager, bundle: bundle))
    XCTAssertEqual(fileManager.requestedGroup, identifier)
    XCTAssertNil(TopShelfSharedStore.appGroupStore(fileManager: fileManager, bundle: bundle))
  }

  func testBuiltAppAndExtensionUseTheSameExpandedGroup() throws {
    let app = Bundle.main
    let identifier = try XCTUnwrap(TopShelfSharedStore.appGroupIdentifier(in: app))
    let extensionBundle = try XCTUnwrap(Bundle(url: app.bundleURL.appendingPathComponent(
      "PlugIns/MoviePilot-TV-TopShelf.appex", isDirectory: true)))
    XCTAssertEqual(TopShelfSharedStore.appGroupIdentifier(in: extensionBundle), identifier)
    for bundle in [app, extensionBundle] {
      let query = try XCTUnwrap(TopShelfCredentials.query("session", bundle: bundle))
      XCTAssertEqual(query[kSecAttrAccessGroup as String] as? String, identifier)
    }
  }

  func testBuiltAppAndExtensionBothRequireArm64() throws {
    let app = Bundle.main
    let topShelf = try XCTUnwrap(Bundle(url: app.bundleURL.appendingPathComponent(
      "PlugIns/MoviePilot-TV-TopShelf.appex", isDirectory: true)))
    for bundle in [app, topShelf] {
      let capabilities = bundle.object(forInfoDictionaryKey: "UIRequiredDeviceCapabilities")
      XCTAssertTrue(
        (capabilities as? [String])?.contains("arm64") == true
          || (capabilities as? [String: Bool])?["arm64"] == true, bundle.bundleURL.lastPathComponent)
    }
  }

  func testBuiltAppAndExtensionUseTheSameTransportSecurityPolicy() throws {
    let app = Bundle.main
    let extensionBundle = try XCTUnwrap(
      Bundle(
        url: app.bundleURL.appendingPathComponent(
          "PlugIns/MoviePilot-TV-TopShelf.appex", isDirectory: true)))
    let appPolicy =
      app.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? NSDictionary ?? [:]
    let extensionPolicy =
      extensionBundle.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? NSDictionary ?? [:]
    // 服务器地址由用户自填，公网 http 域名也必须能连（2026-12-14 用户确认放开）；
    // App 与扩展必须一致，否则扩展的后台刷新会在同样的地址上失败。
    XCTAssertEqual(extensionPolicy, appPolicy)
    XCTAssertEqual(appPolicy["NSAllowsArbitraryLoads"] as? Bool, true)
    // 只允许这一个键：再加 NSAllowsLocalNetworking / …ForMedia / …InWebContent 会让
    // NSAllowsArbitraryLoads 在新系统上被忽略，公网 http 会重新被挡住，而上面两条仍绿。
    XCTAssertEqual(
      Set(appPolicy.allKeys.compactMap { $0 as? String }),
      Set(["NSAllowsArbitraryLoads"]))
  }

  func testBuiltAppCanActuallyAccessTheSharedContainerAndKeychain() throws {
    let store = try XCTUnwrap(TopShelfSharedStore.appGroupStore())
    XCTAssertTrue(store.stateFileURL.path.contains("/TopShelf/"))
    let probe = "signing-test-\(UUID())"
    defer { TopShelfCredentials.delete(probe) }
    XCTAssertTrue(TopShelfCredentials.save("local-signing-probe", sessionID: probe))
    XCTAssertEqual(TopShelfCredentials.read(probe), "local-signing-probe")
  }

  func testMoviePilotPathBoundariesUseRawPathSegments() throws {
    let base = "https://mp.example.com/mp"
    XCTAssertTrue(isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/api/v1/x")), baseURL: base))
    XCTAssertTrue(
      isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/%61pi/v1/x")), baseURL: base))
    // `%2F` 是保留字符，不是路径分隔符：不能让编码斜杠把请求算进 /api/v1/。
    XCTAssertFalse(
      isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/api%2Fv1/x")), baseURL: base))
    // URL.path 会去掉尾斜杠；尾部空段不算 API 内容，/api/v1 和 /api/v1/ 都不能作为边界。
    XCTAssertFalse(
      isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/api/v1")), baseURL: base))
    XCTAssertFalse(
      isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/api/v1/")), baseURL: base))
    XCTAssertTrue(
      isMoviePilotAPIPath(try XCTUnwrap(URL(string: "\(base)/api/v1/x/")), baseURL: base))
    // 原始分段在 /api/v1/ 内，但反代先解码再规范化后会走出父目录：必须拒绝。
    XCTAssertFalse(
      isMoviePilotAPIPath(
        try XCTUnwrap(URL(string: "\(base)/api/v1/foo%2F..%2F..%2Fsecret")), baseURL: base))

    XCTAssertTrue(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/img/0")), baseURL: base))
    XCTAssertTrue(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/cache/image")), baseURL: base))
    // URL.path 去掉尾斜杠后仍匹配缓存图片地址；/img/ 没有索引仍不算受保护。
    XCTAssertTrue(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/cache/image/")), baseURL: base))
    XCTAssertTrue(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/img/0/")), baseURL: base))
    XCTAssertFalse(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/img/")), baseURL: base))
    XCTAssertFalse(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api%2Fv1/system/img/0")), baseURL: base))
    XCTAssertFalse(
      isProtectedMoviePilotImageURL(
        try XCTUnwrap(URL(string: "\(base)/api/v1/system/img%2F..%2Fcache%2Fimage")),
        baseURL: base))
  }

  func testResignedGroupIsUsedByBothContainerAndKeychainFromExecutableMetadata() throws {
    let configured = "group.com.example.SharedLibrary"
    let renamed = configured + ".A1B2C3D4E5"
    let bundle = try configurationBundle(group: configured, entitlements: [
      "com.apple.security.application-groups": ["group.unrelated", renamed],
      "com.apple.developer.team-identifier": "A1B2C3D4E5",
    ])
    let fileManager = AppGroupFileManager(container: FileManager.default.temporaryDirectory)
    XCTAssertNotNil(TopShelfSharedStore.appGroupStore(fileManager: fileManager, bundle: bundle))
    XCTAssertEqual(fileManager.requestedGroup, renamed)
    XCTAssertEqual(TopShelfCredentials.query("probe", bundle: bundle)?[kSecAttrAccessGroup as String] as? String, renamed)
  }

  func testUnrelatedOrUnauthorizedRenamedGroupsNeverBecomeAContainerOrKeychainFallback() throws {
    let configured = "group.com.example.SharedLibrary"
    for groups in [["group.unrelated"], [configured + ".Z9Y8X7W6V5"], [String]()] {
      let bundle = try configurationBundle(group: configured, entitlements: [
        "com.apple.security.application-groups": groups,
        "com.apple.developer.team-identifier": "A1B2C3D4E5",
      ])
      let fileManager = AppGroupFileManager(container: FileManager.default.temporaryDirectory)
      XCTAssertNil(TopShelfSharedStore.appGroupStore(fileManager: fileManager, bundle: bundle))
      XCTAssertNil(fileManager.requestedGroup)
      XCTAssertNil(TopShelfCredentials.query("probe", bundle: bundle))
    }
  }

  func testConfiguredCustomGroupWinsWhenItIsInTheSignature() throws {
    let group = "group.com.example.Custom"
    let bundle = try configurationBundle(group: group, entitlements: [
      "com.apple.security.application-groups": [group, group + ".A1B2C3D4E5"],
      "com.apple.developer.team-identifier": "A1B2C3D4E5",
    ])
    XCTAssertEqual(TopShelfSharedStore.appGroupIdentifier(in: bundle), group)
  }

  func testSigningMetadataRejectsTruncationAndInvalidOffsets() throws {
    let executable = try signedExecutable(entitlements: ["com.apple.security.application-groups": ["group.test"]])
    XCTAssertNotNil(TopShelfSigningMetadata.entitlements(in: executable))
    for length in 0..<executable.count {
      XCTAssertNil(TopShelfSigningMetadata.entitlements(in: Data(executable.prefix(length))))
    }
    for offset in [16, 20, 36, 40, 44, 52, 56, 64, 72] {
      var corrupt = executable
      corrupt.replaceSubrange(offset..<(offset + 4), with: [0xff, 0xff, 0xff, 0xff])
      XCTAssertNil(TopShelfSigningMetadata.entitlements(in: corrupt), "offset \(offset)")
    }
  }

  func testUniversalExecutableReadsTheMatchingArchitecture() throws {
    let executable = try signedExecutable(entitlements: ["marker": "arm64"])
    var fat = Data()
    appendUInt32(0xcafebabe, to: &fat, bigEndian: true)
    appendUInt32(1, to: &fat, bigEndian: true)
    for value: UInt32 in [0x0100000c, 0, 28, UInt32(executable.count), 0] {
      appendUInt32(value, to: &fat, bigEndian: true)
    }
    fat.append(executable)
    XCTAssertEqual(TopShelfSigningMetadata.entitlements(in: fat, cpuType: 0x0100000c)?["marker"] as? String, "arm64")
    XCTAssertNil(TopShelfSigningMetadata.entitlements(in: fat, cpuType: 0x01000007))
  }

  private func configurationBundle(group: Any?, entitlements: [String: Any]? = nil, scheme: Any? = nil) throws -> Bundle {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).bundle", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    var info: [String: Any] = ["CFBundleIdentifier": "test.\(UUID().uuidString)", "CFBundlePackageType": "BNDL"]
    info["TopShelfAppGroupIdentifier"] = group
    info["TopShelfURLScheme"] = scheme
    if let entitlements {
      info["CFBundleExecutable"] = "Fixture"
      try signedExecutable(entitlements: entitlements).write(to: url.appendingPathComponent("Fixture"))
    }
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: url.appendingPathComponent("Info.plist"))
    return try XCTUnwrap(Bundle(url: url))
  }

  private func signedExecutable(entitlements: [String: Any]) throws -> Data {
    let xml = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
    var signature = Data()
    for value: UInt32 in [0xfade0cc0, UInt32(28 + xml.count), 1, 5, 20, 0xfade7171, UInt32(8 + xml.count)] {
      appendUInt32(value, to: &signature, bigEndian: true)
    }
    signature.append(xml)
    var executable = Data()
    for value: UInt32 in [0xfeedfacf, 0x0100000c, 0, 2, 1, 16, 0, 0, 0x1d, 16, 48, UInt32(signature.count)] {
      appendUInt32(value, to: &executable)
    }
    executable.append(signature)
    return executable
  }

  private func appendUInt32(_ value: UInt32, to data: inout Data, bigEndian: Bool = false) {
    let shifts = bigEndian ? [24, 16, 8, 0] : [0, 8, 16, 24]
    data.append(contentsOf: shifts.map { UInt8(truncatingIfNeeded: value >> $0) })
  }

  func testOlderSnapshotWithTwelveCardsStillPresentsOnlySix() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let image = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "limit"
    )
    let original = sharedState()
    let payload = routePayload()
    let selection = try XCTUnwrap(original.selection)
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a", selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a", selection: selection, generatedAt: Date(),
          items: try (1...12).map {
            TopShelfSnapshotItem(
              identifier: "card-\($0)", title: "卡片\($0)", imageRelativePath: image,
              displayURL: try TopShelfDeepLink.url(for: payload)
            )
          }
        )
      ))
    XCTAssertEqual(store.presentation(at: Date())?.items.count, 6)
  }

  func testResourcePreparationDoesNotHoldFileLocksBetweenOperations() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let preparation = try store.beginResourcePreparation()
    defer { try? preparation.finish() }
    XCTAssertEqual(try TopShelfTestArtwork.heldFileLocks(in: fixture.containerURL), [])
    _ = try preparation.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "waiting")
    XCTAssertEqual(try TopShelfTestArtwork.heldFileLocks(in: fixture.containerURL), [],
      "文件操作之间可能等待网络或被系统挂起，不能保留内核文件锁")
  }

  func testOldBatchReceivesFullGraceWhenItLeavesCurrentAndPrevious() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    var base = sharedState()
    base.snapshot = nil
    try store.saveState(base)
    func publish(_ value: UInt8) throws {
      let card = try store.writeImage(
        TopShelfImageResource(data: Data([value]), fileExtension: "jpg"), cacheKey: "card")
      let snapshot = TopShelfSnapshot(
        sessionID: "session-a", selection: try XCTUnwrap(base.selection), generatedAt: Date(),
        items: [TopShelfSnapshotItem(
          identifier: "\(value)", title: "批次\(value)", imageRelativePath: card,
          displayURL: try TopShelfDeepLink.url(for: routePayload(mediaID: "\(value)")))])
      try store.publish(snapshot, replacing: XCTUnwrap(store.loadState()))
    }
    try publish(1)
    let original = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    try publish(2)
    try publish(3)
    let retiredAt = Date()
    try store.pruneResources(
      keepingRelativePaths: [], now: retiredAt.addingTimeInterval(12 * 3600), gracePeriod: 86400)
    let retained = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
    for (path, bytes) in original {
      XCTAssertTrue(retained[path] == bytes, "刚退出保护的图片应完整保留：\(path)")
    }
    try store.pruneResources(
      keepingRelativePaths: [], now: retiredAt.addingTimeInterval(26 * 3600), gracePeriod: 86400)
    let expired = try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL)
    XCTAssertTrue(Set(original.keys).isDisjoint(with: expired.keys))
    XCTAssertEqual(try store.loadState()?.snapshot?.items.first?.title, "批次3")
    XCTAssertEqual(try store.loadState()?.previousSnapshot?.items.first?.title, "批次2")
  }

  func testImagesWithSameKeyAndDifferentBytesDoNotOverwritePublishedFiles() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let original = Data([1, 2, 3])
    let replacement = Data([4, 5, 6])
    let old = try store.writeImage(
      TopShelfImageResource(data: original, fileExtension: "jpg"), cacheKey: "owner|same-url")
    let new = try store.writeImage(
      TopShelfImageResource(data: replacement, fileExtension: "jpg"), cacheKey: "owner|same-url")
    XCTAssertNotEqual(old, new)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.imageURL(relativePath: old))), original)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.imageURL(relativePath: new))), replacement)
  }

  func testFinishingFailedBatchPreservesAnotherActiveWriterAndReclaimsSharedOrphans() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let loser = try store.beginResourcePreparation()
    let winner = try store.beginResourcePreparation()
    let shared = TopShelfImageResource(data: Data([1]), fileExtension: "jpg")
    let first = try loser.writeImage(shared, cacheKey: "same")
    let second = try winner.writeImage(shared, cacheKey: "same")
    XCTAssertEqual(first, second)
    let privateImage = try loser.writeImage(
      TopShelfImageResource(data: Data([2]), fileExtension: "jpg"), cacheKey: "loser")
    let activeImage = try winner.writeImage(
      TopShelfImageResource(data: Data([3]), fileExtension: "jpg"), cacheKey: "winner")
    let activeURL = try XCTUnwrap(store.imageURL(relativePath: activeImage))
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    try loser.finish()
    XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path))
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(store.imageURL(relativePath: first)).path))
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(store.imageURL(relativePath: privateImage)).path))
    let anotherStore = TopShelfSharedStore(containerURL: fixture.containerURL)
    try anotherStore.pruneResources(keepingRelativePaths: [], now: Date(), gracePeriod: 0)
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: activeURL.path), "另一个存储实例也必须识别尚未过期的准备清单")
    try winner.finish()
    XCTAssertTrue(try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL).isEmpty)
  }

  func testRejectedPublisherCleanupPreservesLatestAndPreviousSnapshotsAfterGracePeriod() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let initial = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "same-url")
    try store.saveState(sharedState(imagePath: initial))
    let previous = try XCTUnwrap(store.loadState())
    let loser = try store.beginResourcePreparation()
    let unused = try loser.writeImage(
      TopShelfImageResource(data: Data([2]), fileExtension: "jpg"), cacheKey: "same-url")
    let winner = try store.beginResourcePreparation()
    let current = try winner.writeImage(
      TopShelfImageResource(data: Data([3]), fileExtension: "jpg"), cacheKey: "same-url")
    try winner.publish(try XCTUnwrap(sharedState(imagePath: current).snapshot), replacing: previous)
    try winner.finish()
    let published = try XCTUnwrap(store.loadState())
    XCTAssertEqual(published.previousSnapshot, previous.snapshot)
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    XCTAssertThrowsError(
      try loser.publish(try XCTUnwrap(sharedState(imagePath: unused).snapshot), replacing: previous)
    )
    try loser.finish()
    XCTAssertEqual(try store.loadState(), published)
    let paths = Set(try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL).keys)
    XCTAssertTrue(paths.contains(initial))
    XCTAssertTrue(paths.contains(current))
    XCTAssertFalse(paths.contains(unused))
    try store.pruneResources(keepingRelativePaths: [], now: Date(), gracePeriod: 0)
    XCTAssertEqual(Set(try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL).keys), paths)
  }

  func testNextPreparationReclaimsAbandonedFilesWithoutDeletingPublishedReferences() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let published = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "published")
    try store.saveState(sharedState(imagePath: published))
    let orphan = try store.writeImage(
      TopShelfImageResource(data: Data([2]), fileExtension: "jpg"), cacheKey: "orphan")
    // 旧版本还存过详情和卡片索引，现在没有代码读取。
    let root = fixture.containerURL.appendingPathComponent("Library/Caches/TopShelf")
    for name in ["details", "cards"] {
      let folder = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("old".utf8).write(to: folder.appendingPathComponent("old.json"))
    }
    let directory = fixture.containerURL.appendingPathComponent(
      "Library/Caches/TopShelf/preparations/abandoned")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data().write(to: directory.appendingPathComponent("lease.lock"))
    try JSONEncoder().encode([orphan, published]).write(
      to: directory.appendingPathComponent("resources.json"))
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-3 * 86400)],
      ofItemAtPath: directory.appendingPathComponent("resources.json").path)
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    let resources = try store.beginResourcePreparation()
    defer { try? resources.finish() }
    XCTAssertEqual(Set(try TopShelfTestArtwork.resourceFiles(in: fixture.containerURL).keys), [published])
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    XCTAssertEqual(
      try Data(contentsOf: XCTUnwrap(store.imageURL(relativePath: published))), Data([1]))
  }

  func testCancelledReuseKeepsOlderPublishedImageForGracePeriod() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    var paths: [String] = []
    for value in [UInt8(1), 2, 3] {
      let path = try store.writeImage(
        TopShelfImageResource(data: Data([value]), fileExtension: "jpg"), cacheKey: "same-url")
      let state = sharedState(imagePath: path)
      if let previous = try store.loadState() {
        try store.publish(try XCTUnwrap(state.snapshot), replacing: previous)
      } else {
        try store.saveState(state)
      }
      paths.append(path)
    }
    let preparation = try store.beginResourcePreparation()
    let reused = try preparation.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "same-url")
    XCTAssertEqual(reused, paths[0])
    try preparation.finish()
    let oldest = try XCTUnwrap(store.imageURL(relativePath: paths[0]))
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: oldest.path),
      "同一深链已更新三批，系统仍可能持有更早批次的图片 URL")
    try store.pruneResources(
      keepingRelativePaths: [], now: Date().addingTimeInterval(2 * 86400), gracePeriod: 86400)
    XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
    for path in paths.dropFirst() {
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: try XCTUnwrap(store.imageURL(relativePath: path)).path))
    }
  }

  func testCreatorFinishingAfterAnotherPublisherKeepsRetiredImageForGracePeriod() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    var base = sharedState()
    base.snapshot = nil
    try store.saveState(base)
    let delayed = try store.beginResourcePreparation()
    let original = try delayed.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "same-url")
    let publisher = try store.beginResourcePreparation()
    let shared = try publisher.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "same-url")
    XCTAssertEqual(shared, original)
    try publisher.publish(try XCTUnwrap(sharedState(imagePath: shared).snapshot), replacing: base)
    try publisher.finish()
    for value in [UInt8(2), 3] {
      let next = try store.beginResourcePreparation()
      let path = try next.writeImage(
        TopShelfImageResource(data: Data([value]), fileExtension: "jpg"), cacheKey: "same-url")
      try next.publish(
        try XCTUnwrap(sharedState(imagePath: path).snapshot),
        replacing: XCTUnwrap(store.loadState()))
      try next.finish()
    }
    try delayed.finish()
    XCTAssertEqual(
      try Data(contentsOf: XCTUnwrap(store.imageURL(relativePath: original))), Data([1]))
  }

  func testExpiredPreparationCannotResumeWritingOrPublishAfterCleanup() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let published = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "published")
    try store.saveState(sharedState(imagePath: published))
    let expected = try XCTUnwrap(store.loadState())
    let preparation = try store.beginResourcePreparation()
    let path = try preparation.writeImage(
      TopShelfImageResource(data: Data([2]), fileExtension: "jpg"), cacheKey: "pending")
    let snapshot = try XCTUnwrap(sharedState(imagePath: path).snapshot)
    let root = fixture.containerURL.appendingPathComponent("Library/Caches/TopShelf/preparations")
    let directory = try XCTUnwrap(FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: nil).first)
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-3 * 86400)],
      ofItemAtPath: directory.appendingPathComponent("resources.json").path)
    XCTAssertThrowsError(
      try preparation.writeImage(
        TopShelfImageResource(data: Data([3]), fileExtension: "jpg"), cacheKey: "late")
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertThrowsError(try preparation.publish(snapshot, replacing: expected)) {
      XCTAssertTrue($0 is CancellationError)
    }
    try TopShelfTestArtwork.ageResources(in: fixture.containerURL, by: 3 * 86400)
    let anotherStore = TopShelfSharedStore(containerURL: fixture.containerURL)
    try anotherStore.pruneResources(keepingRelativePaths: [], now: Date(), gracePeriod: 86400)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(store.imageURL(relativePath: path)).path))
    XCTAssertThrowsError(try preparation.publish(snapshot, replacing: expected))
    try preparation.finish()
    XCTAssertEqual(try store.loadState(), expected)
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.imageURL(relativePath: published))), Data([1]))
  }

  func testPreparationCannotPublishMissingOrUnownedResources() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    var expected = sharedState()
    expected.snapshot = nil
    try store.saveState(expected)
    let preparation = try store.beginResourcePreparation()
    defer { try? preparation.finish() }
    let foreign = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "foreign")
    XCTAssertThrowsError(try preparation.publish(
      XCTUnwrap(sharedState(imagePath: foreign).snapshot), replacing: expected))
    let owned = try preparation.writeImage(
      TopShelfImageResource(data: Data([2]), fileExtension: "jpg"), cacheKey: "owned")
    try FileManager.default.removeItem(at: XCTUnwrap(store.imageURL(relativePath: owned)))
    XCTAssertThrowsError(try preparation.publish(
      XCTUnwrap(sharedState(imagePath: owned).snapshot), replacing: expected))
    XCTAssertEqual(try store.loadState(), expected)
  }

  func testBuiltAppAndExtensionGenerateLinksForRegisteredTestingScheme() throws {
    let extensionBundle = try XCTUnwrap(
      Bundle(
        url: Bundle.main.bundleURL.appendingPathComponent(
          "PlugIns/MoviePilot-TV-TopShelf.appex", isDirectory: true)))
    let registered = try XCTUnwrap(
      Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes")
        as? [[String: Any]])
    let schemes = registered.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
    XCTAssertEqual(schemes, ["moviepilot-tv-tests"])
    let payload = routePayload()
    for bundle in [Bundle.main, extensionBundle] {
      let url = try TopShelfDeepLink.url(for: payload, bundle: bundle)
      XCTAssertEqual(url.scheme, schemes.first)
      XCTAssertEqual(TopShelfDeepLink.payload(from: url), payload)
      XCTAssertEqual(TopShelfDeepLink.payload(from: url, bundle: extensionBundle), payload)
    }
  }

  func testTestingAndDailySchemesDoNotAcceptEachOthersLinks() throws {
    let daily = try configurationBundle(group: nil, scheme: "moviepilot-tv")
    let testing = try configurationBundle(group: nil, scheme: "moviepilot-tv-tests")
    let payload = routePayload()
    let dailyURL = try TopShelfDeepLink.url(for: payload, bundle: daily)
    let testingURL = try TopShelfDeepLink.url(for: payload, bundle: testing)
    XCTAssertEqual(dailyURL.scheme, "moviepilot-tv")
    XCTAssertEqual(testingURL.scheme, "moviepilot-tv-tests")
    XCTAssertNil(TopShelfDeepLink.payload(from: dailyURL, bundle: testing))
    XCTAssertNil(TopShelfDeepLink.payload(from: testingURL, bundle: daily))
    XCTAssertEqual(TopShelfDeepLink.payload(from: testingURL, bundle: testing), payload)
  }

  func testMissingOrUnexpandedSchemeDoesNotGenerateADeepLink() throws {
    let invalid: [Any?] = [nil, "", "$(APP_URL_SCHEME)", "invalid scheme", 42]
    for value in invalid {
      let bundle = try configurationBundle(group: nil, scheme: value)
      XCTAssertThrowsError(try TopShelfDeepLink.url(for: routePayload(), bundle: bundle))
      XCTAssertNil(
        TopShelfDeepLink.payload(
          from: try TopShelfDeepLink.url(for: routePayload()), bundle: bundle))
    }
  }

  func testDeepLinkRoundTripsUnicodeAndReservedCharactersExactlyOnce() throws {
    let payload = routePayload(
      source: "插件/豆瓣+bangumi&x=y%25",
      mediaID: "媒体/42?part=1&name=空 格+号",
      title: "葬送的芙莉莲 / 100% + 特别篇"
    )

    let url = try TopShelfDeepLink.url(for: payload)

    XCTAssertEqual(url.scheme, TopShelfDeepLink.scheme())
    XCTAssertEqual(url.host, "top-shelf")
    XCTAssertEqual(url.path, "/media")
    XCTAssertEqual(TopShelfDeepLink.payload(from: url), payload)
    XCTAssertFalse(url.absoluteString.contains("空 格"))
  }

  func testDeepLinkRequiresExplicitEntryOrigin() throws {
    let encoded = try JSONEncoder().encode(routePayload())
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object.removeValue(forKey: "entryOrigin")
    let data = try JSONSerialization.data(withJSONObject: object)
    var components = try XCTUnwrap(URLComponents(
      url: TopShelfDeepLink.url(for: routePayload()), resolvingAgainstBaseURL: false))
    components.queryItems = [URLQueryItem(name: "payload", value: data.base64EncodedString())]
    XCTAssertNil(TopShelfDeepLink.payload(from: try XCTUnwrap(components.url)))
  }

  func testDeepLinkRejectsUnknownBoundaryAndMalformedPayload() throws {
    let valid = try TopShelfDeepLink.url(for: routePayload())
    var components = try XCTUnwrap(URLComponents(url: valid, resolvingAgainstBaseURL: false))

    components.scheme = "https"
    XCTAssertNil(TopShelfDeepLink.payload(from: try XCTUnwrap(components.url)))

    components.scheme = valid.scheme
    components.host = "other"
    XCTAssertNil(TopShelfDeepLink.payload(from: try XCTUnwrap(components.url)))

    components.host = "top-shelf"
    components.path = "/play"
    XCTAssertNil(TopShelfDeepLink.payload(from: try XCTUnwrap(components.url)))

    components.path = "/media"
    components.queryItems = [URLQueryItem(name: "payload", value: "%%%not-base64%%%")]
    XCTAssertNil(TopShelfDeepLink.payload(from: try XCTUnwrap(components.url)))
  }

  func testStoreAtomicallyRoundTripsSharedState() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let state = sharedState()

    try store.saveState(state)

    XCTAssertEqual(try store.loadState(), state)
  }

  func testStoreRejectsUnsupportedSchemaAndCorruptJSON() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)

    var unsupported = sharedState()
    unsupported.schemaVersion = TopShelfSharedState.currentSchemaVersion + 1
    try store.saveState(unsupported)
    XCTAssertThrowsError(try store.loadState()) { error in
      XCTAssertEqual(error as? TopShelfSharedStoreError, .unsupportedSchema)
    }

    try Data("{not-json".utf8).write(to: store.stateFileURL, options: .atomic)
    XCTAssertThrowsError(try store.loadState())
  }

  func testStrongInvalidationPublishesNoOldSnapshotWhenDisabledWriteFails() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let goodStore = TopShelfSharedStore(containerURL: fixture.containerURL)
    let path = try goodStore.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "old-valid"
    )
    try goodStore.saveState(sharedState(sessionID: "session-a", imagePath: path))
    XCTAssertNotNil(goodStore.presentation(at: Date()))

    let failingStore = TopShelfSharedStore(
      containerURL: fixture.containerURL,
      writeData: { _, _ in throw TestFailure.injectedWriteFailure }
    )
    let disabled = TopShelfSharedState.disabled(selection: nil)

    XCTAssertThrowsError(try failingStore.invalidatePublishedState(disabled))

    let independentReader = TopShelfSharedStore(containerURL: fixture.containerURL)
    XCTAssertNil(try independentReader.loadState())
    XCTAssertFalse(FileManager.default.fileExists(atPath: independentReader.stateFileURL.path))
  }

  func testFailedCacheWriteDuringRevocationCannotRecoverPreviousOwnerFromPreferences() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let suite = "top-shelf-revoke-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TopShelfSharedStore(
      containerURL: fixture.containerURL, persistentDefaults: defaults)
    try store.saveState(sharedState())
    let failing = TopShelfSharedStore(
      containerURL: fixture.containerURL, persistentDefaults: defaults,
      writeData: { _, _ in throw TestFailure.injectedWriteFailure })
    XCTAssertThrowsError(try failing.invalidatePublishedState(.disabled(selection: nil)))
    try FileManager.default.removeItem(
      at: fixture.containerURL.appendingPathComponent("Library/Caches"))
    let reopened = TopShelfSharedStore(
      containerURL: fixture.containerURL,
      persistentDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    XCTAssertNil(try reopened.loadState()?.activeSessionID)
    XCTAssertNil(reopened.presentation(at: Date()))
  }

  func testImageURLRejectsTraversalOutsideSharedImageDirectory() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)

    XCTAssertNil(store.imageURL(relativePath: "../state.json"))
    XCTAssertNil(store.imageURL(relativePath: "/tmp/foreign.jpg"))
    XCTAssertNotNil(store.imageURL(relativePath: "images/session-a/poster.jpg"))
  }

  func testPruneImagesKeepsCurrentPreviousAndRecentOrphans() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let resource = TopShelfImageResource(data: Data([1, 2, 3]), fileExtension: "jpg")
    let current = try store.writeImage(resource, cacheKey: "current")
    let previous = try store.writeImage(resource, cacheKey: "previous")
    let oldOrphan = try store.writeImage(resource, cacheKey: "old-orphan")
    let recentOrphan = try store.writeImage(resource, cacheKey: "recent-orphan")
    let now = Date()
    let oldURL = try XCTUnwrap(store.imageURL(relativePath: oldOrphan))
    try FileManager.default.setAttributes(
      [.modificationDate: now.addingTimeInterval(-7_200)],
      ofItemAtPath: oldURL.path
    )

    try store.pruneResources(
      keepingRelativePaths: [current, previous],
      now: now,
      gracePeriod: 3_600
    )

    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(store.imageURL(relativePath: current)).path
      ))
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(store.imageURL(relativePath: previous)).path
      ))
    XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(store.imageURL(relativePath: recentOrphan)).path
      ))
  }

  func testPresentationResolvesOnlyCompleteCurrentSnapshot() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let now = Date(timeIntervalSince1970: 1_700_000_100)
    let selection = TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势")
    let imagePath = try store.writeImage(
      TopShelfImageResource(data: Data([1, 2, 3]), fileExtension: "jpg"),
      cacheKey: "presentation"
    )
    let displayURL = try TopShelfDeepLink.url(for: routePayload())
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: selection,
          generatedAt: now.addingTimeInterval(-60),
          items: [
            TopShelfSnapshotItem(
              identifier: "themoviedb:550",
              title: "Fight Club",
              imageRelativePath: imagePath,
              displayURL: displayURL
            )
          ]
        )
      )
    )

    let presentation = try XCTUnwrap(store.presentation(at: now))

    XCTAssertEqual(presentation.title, selection.title)
    XCTAssertEqual(presentation.items.first?.identifier, "themoviedb:550")
    XCTAssertEqual(presentation.items.first?.displayURL, displayURL)
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: try XCTUnwrap(presentation.items.first?.imageURL).path
      ))
  }

  func testPresentationRejectsForeignOwnerAndEmptyBatches() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let selection = TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势")

    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-b",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: selection,
          generatedAt: now,
          items: []
        )
      )
    )
    XCTAssertNil(store.presentation(at: now))

    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: TopShelfSelection(shelfID: "other", title: "其它"),
          generatedAt: now,
          items: []
        )
      )
    )
    XCTAssertNil(store.presentation(at: now))

    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: selection,
          generatedAt: now.addingTimeInterval(-30 * 24 * 60 * 60),
          items: []
        )
      )
    )
    XCTAssertNil(store.presentation(at: now))
  }

  func testPresentationSkipsMissingImageButKeepsCardFromOlderVersion() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let selection = TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势")
    let olderURL = try TopShelfTestArtwork.olderVersionLink(
      for: routePayload(), sessionID: "session-b", accountKey: "8899001122334455")
    let missingImageItem = TopShelfSnapshotItem(
      identifier: "themoviedb:550",
      title: "Fight Club",
      imageRelativePath: "images/missing.jpg",
      displayURL: olderURL
    )
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: selection,
          generatedAt: now,
          items: [missingImageItem]
        )
      )
    )

    XCTAssertNil(store.presentation(at: now))

    let imagePath = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"),
      cacheKey: "older-version"
    )
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion,
        activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a",
          selection: selection,
          generatedAt: now,
          items: [
            TopShelfSnapshotItem(
              identifier: missingImageItem.identifier,
              title: missingImageItem.title,
              imageRelativePath: imagePath,
              displayURL: olderURL
            )
          ]
        )
      )
    )
    XCTAssertEqual(store.presentation(at: now)?.items.first?.displayURL, olderURL)
  }

  func testSharedStateAndImagesLiveUnderSharedCachesAndCardFindsItsImage() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let path = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "preview"
    )
    let state = sharedState(sessionID: "session-a", imagePath: path)
    try store.saveState(state)
    let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: state.snapshot!.items[0].displayURL))
    XCTAssertEqual(
      store.stateFileURL,
      fixture.containerURL.appendingPathComponent("Library/Caches/TopShelf/state.json"))
    XCTAssertEqual(store.cardImageURL(for: payload), store.imageURL(relativePath: path))
    XCTAssertNil(store.cardImageURL(for: routePayload(mediaID: "551")), "只认已发布的卡片")
    try FileManager.default.removeItem(at: store.imageURL(relativePath: path)!)
    XCTAssertNil(store.cardImageURL(for: payload))
  }

  /// 旧版本用海报顶替的卡片，升级后要重新取横图，不能一直沿用。
  func testPosterCardFromOlderVersionIsFetchedAgain() async throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let image = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "card")
    func olderItem(_ id: String, isPoster: Bool) throws -> TopShelfSnapshotItem {
      try JSONDecoder().decode(
        TopShelfSnapshotItem.self,
        from: JSONSerialization.data(withJSONObject: [
          "identifier": id, "title": "旧卡片", "imageRelativePath": image,
          "displayURL": "moviepilot-tv://top-shelf/media", "detailRelativePath": "details/a.json",
          "backgroundRelativePath": image, "backgroundIsPoster": isPoster,
        ]))
    }
    let snapshot = TopShelfSnapshot(
      sessionID: "session-a", selection: TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势"),
      generatedAt: Date(),
      items: [try olderItem("poster", isPoster: true), try olderItem("backdrop", isPoster: false)])
    let resources = try store.beginResourcePreparation()
    defer { try? resources.finish() }
    var downloads = 0
    for prior in snapshot.items {
      let card = try await resources.prepareCard(
        identifier: prior.identifier, title: prior.title, displayURL: prior.displayURL,
        previous: snapshot, at: Date(), cacheKeyPrefix: "test|",
        sources: { _ in
          TopShelfImageSources(
            backdrops: [.init(url: URL(string: "https://images.local/new.jpg")!)], posters: [], detailFailed: false)
        },
        authenticationFailed: { _ in false },
        fetch: { _ in
          downloads += 1
          return TopShelfImageResource(data: Data([2]), fileExtension: "jpg")
        })
      if prior.identifier == "poster" {
        XCTAssertNotEqual(try XCTUnwrap(card).imageRelativePath, image)
      } else {
        XCTAssertEqual(card?.imageRelativePath, image)
      }
    }
    XCTAssertEqual(downloads, 1)
    let retrying = TopShelfSnapshotItem(
      identifier: "new", title: "新卡片", imageRelativePath: image,
      displayURL: try TopShelfDeepLink.url(for: routePayload()), needsImageRetry: true)
    let restored = try JSONDecoder().decode(
      TopShelfSnapshotItem.self, from: JSONEncoder().encode(retrying))
    XCTAssertEqual(restored, retrying)
  }

  func testFreshnessDependsOnCompletenessAndExactInputs() throws {
    let fixture = try StoreFixture()
    defer { fixture.cleanup() }
    let store = TopShelfSharedStore(containerURL: fixture.containerURL)
    let image = try store.writeImage(
      TopShelfImageResource(data: Data([1]), fileExtension: "jpg"), cacheKey: "card")
    let selection = TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势")
    let generatedAt = Date(timeIntervalSince1970: 1_700_000_000)
    func configuration(cache: Bool = false) -> TopShelfRefreshConfiguration {
      TopShelfRefreshConfiguration(
        sessionID: "session-a", accountKey: "0011223344556677", baseURL: "https://mp.local",
        useImageCache: cache, bangumiProxyEnabled: false, bangumiImageDomain: nil)
    }
    func state(count: Int = 6, retrying: Int? = nil) throws -> TopShelfSharedState {
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion, activeSessionID: "session-a",
        selection: selection,
        snapshot: TopShelfSnapshot(
          sessionID: "session-a", selection: selection, generatedAt: generatedAt,
          items: try (0..<count).map {
            TopShelfSnapshotItem(
              identifier: "card-\($0)", title: "卡片\($0)", imageRelativePath: image,
              displayURL: try TopShelfDeepLink.url(for: routePayload()),
              needsImageRetry: $0 == retrying ? true : nil)
          }, refreshConfiguration: configuration()))
    }
    func isFresh(
      _ state: TopShelfSharedState?, after age: TimeInterval, cache: Bool = false
    ) -> Bool {
      store.isFresh(
        state, configuration: configuration(cache: cache), at: generatedAt.addingTimeInterval(age))
    }
    let complete = try state()
    XCTAssertTrue(isFresh(complete, after: 0))
    XCTAssertTrue(isFresh(complete, after: 6 * 3600 - 1))
    XCTAssertFalse(isFresh(complete, after: 6 * 3600))
    XCTAssertFalse(isFresh(complete, after: -60), "时钟往回调过时重新取")
    XCTAssertFalse(isFresh(complete, after: 60, cache: true), "图片设置变了")
    for incomplete in [try state(count: 5), try state(retrying: 3)] {
      XCTAssertTrue(isFresh(incomplete, after: 1799))
      XCTAssertFalse(isFresh(incomplete, after: 1800))
    }
    var other = complete
    other.activeSessionID = "session-b"
    XCTAssertFalse(isFresh(other, after: 60))
    XCTAssertFalse(isFresh(nil, after: 60))
    try FileManager.default.removeItem(at: XCTUnwrap(store.imageURL(relativePath: image)))
    XCTAssertFalse(isFresh(complete, after: 60), "图片被系统清掉后要重新取")
  }

  private func routePayload(
    source: String? = "themoviedb",
    mediaID: String? = "550",
    title: String? = "Fight Club"
  ) -> TopShelfRoutePayload {
    TopShelfRoutePayload(
      entryOrigin: .recommend,
      source: source,
      mediaID: mediaID,
      mediaIDPrefix: "tmdb",
      tmdbID: 550,
      doubanID: "1292001",
      bangumiID: nil,
      anilistID: nil,
      imdbID: "tt0137523",
      tvdbID: nil,
      title: title,
      type: "电影",
      year: "1999",
      season: nil,
      posterPath: "https://images.example/poster?x=1&y=2",
      collectionID: nil
    )
  }

  private func sharedState(
    sessionID: String = "session-a", imagePath: String = "images/session-a/poster.jpg"
  ) -> TopShelfSharedState {
    let selection = TopShelfSelection(shelfID: "recommend/tmdb_trending", title: "流行趋势")
    let payload = routePayload()
    let item = TopShelfSnapshotItem(
      identifier: payload.cardIdentifier!,
      title: "Fight Club",
      imageRelativePath: imagePath,
      displayURL: try! TopShelfDeepLink.url(for: payload)
    )
    return TopShelfSharedState(
      schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: sessionID,
      selection: selection,
      snapshot: TopShelfSnapshot(
        sessionID: sessionID,
        selection: selection,
        generatedAt: Date(),
        items: [item]
      )
    )
  }
}

private enum TestFailure: Error {
  case injectedWriteFailure
}

private struct StoreFixture {
  let containerURL: URL

  init() throws {
    containerURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("TopShelfSharedTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: containerURL,
      withIntermediateDirectories: true
    )
  }

  func cleanup() {
    try? FileManager.default.removeItem(at: containerURL)
  }
}
