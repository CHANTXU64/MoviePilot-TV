import XCTest

@testable import MoviePilot_TV

final class CompatibilityManifestTests: XCTestCase {
  func testSegmentMatchReturnsAllVerifiedVersions() {
    let data = ManifestFixture.document([("0.99", ["v3.2.15", "v3.2.16", "v3.2.17"])])
    XCTAssertEqual(
      ManifestFixture.versions(from: data, appVersion: "v0.99.1")?.map(\.description),
      ["v3.2.15", "v3.2.16", "v3.2.17"])
    XCTAssertEqual(
      ManifestFixture.versions(from: data, appVersion: " 0.99.7 \n")?.count, 3)
  }

  func testExactTVVersionWinsOverSegment() {
    let data = ManifestFixture.document([("0.99", ["v3.2.15"]), ("0.99.1", ["v3.2.16"])])
    XCTAssertEqual(
      ManifestFixture.versions(from: data, appVersion: "v0.99.1")?.map(\.description),
      ["v3.2.16"])
    // 精确段只覆盖自己，其他补丁号仍用版本段。
    XCTAssertEqual(
      ManifestFixture.versions(from: data, appVersion: "v0.99.2")?.map(\.description),
      ["v3.2.15"])
  }

  func testOtherTVSegmentsAreIgnored() {
    let data = ManifestFixture.document([("0.98", ["v3.2.15"]), ("1.0", ["v3.2.16"])])
    XCTAssertNil(
      ManifestFixture.versions(from: data, appVersion: "v0.99.1"),
      "没有本机 TV 版本的段时不能替换本机结果")
    XCTAssertEqual(
      ManifestFixture.versions(from: data, appVersion: "v1.0.0")?.map(\.description),
      ["v3.2.16"])
  }

  func testWildcardSegmentMatchesThreeComponentAppVersion() {
    let data = ManifestFixture.document([("v0.99.x", ["v3.2.15"])])
    XCTAssertEqual(ManifestFixture.versions(from: data, appVersion: "0.99.3")?.map(\.description), ["v3.2.15"])
    XCTAssertNil(ManifestFixture.versions(from: data, appVersion: "0.99.3-beta"))
    XCTAssertNil(ManifestFixture.versions(from: data, appVersion: "0.99"))
  }

  func testMalformedOrDuplicateTVSelectorsRejectDocument() {
    let valid = ("0.99.1", ["v3.2.16"])
    for malformed in ["0.99.1 draft", "0.99.1-beta", "v 0.99.1", "v-0.99.1", "---0.99.1", "0.99.x.y"] {
      let data = ManifestFixture.document([(malformed, ["v3.2.15"]), valid])
      XCTAssertNil(CompatibilityManifest.supportedDocument(from: data), malformed)
    }
    for selectors in [["0.99.1", "v0.99.1"], ["0.99", "0.99.x"]] {
      let data = ManifestFixture.document(selectors.map { ($0, ["v3.2.15"]) })
      XCTAssertNil(CompatibilityManifest.supportedDocument(from: data))
    }
  }

  func testInvalidBackendVersionRejectsOnlyItsMatchedSegment() {
    let data = ManifestFixture.document([
      ("0.99", ["v3.2.15", "latest"]), ("0.98.1", ["v3.2.14"]),
    ])
    XCTAssertNil(ManifestFixture.versions(from: data, appVersion: "v0.99.1"))
    XCTAssertEqual(ManifestFixture.versions(from: data, appVersion: "v0.98.1")?.map(\.description), ["v3.2.14"])
  }

  func testMalformedDocumentsAreIgnored() {
    let rejected: [Data] = [
      Data("not json".utf8),
      Data(#"{"version":1}"#.utf8),
      ManifestFixture.document([("0.99", ["v3.2"])]),
      ManifestFixture.document([("0.99", ["v3.2.15-1-2"])]),
      Data(#"{"segments":[{"tvVersion":"0.99"}]}"#.utf8),
    ]
    for data in rejected {
      XCTAssertNil(ManifestFixture.versions(from: data, appVersion: "v0.99.1"))
    }

    // 合法文档但没有匹配段：同样不能替换本机结果。
    let unmatched = ManifestFixture.document([("0.98", ["v3.2.15"])])
    XCTAssertNil(ManifestFixture.versions(from: unmatched, appVersion: "v0.99.1"))

    // 有匹配段但数组为空：表示全部撤销，必须和“没有匹配段”区分开。
    let revokedAll = ManifestFixture.document([("0.99", [])])
    XCTAssertEqual(
      ManifestFixture.versions(from: revokedAll, appVersion: "v0.99.1")?.isEmpty, true)
  }

  func testDisplayRegistryAddsVerifiedVersionsAboveMinimum() {
    // 内置表故意留出 v3.0.5、v3.0.7 两个空档，最早为 v3.0.4、最新为 v3.0.10-1。
    let builtIn = BackendCompatibilityRegistry(
      versions: ["v3.0.4", "v3.0.6", "v3.0.10-1"].map { MoviePilotVersion($0)! })
    let merged = CompatibilityManifest.displayRegistry(
      adding: ["v3.0.3", "v3.0.5", "v3.0.6", "v3.0.11"].compactMap { MoviePilotVersion($0) },
      to: builtIn)

    XCTAssertEqual(merged.status(for: "v3.0.5"), .registered, "远端可以补登内置表遗漏的中间版本")
    XCTAssertEqual(merged.status(for: "v3.0.11"), .registered)
    XCTAssertEqual(merged.latestVersion.description, "v3.0.11")
    XCTAssertEqual(merged.status(for: "v3.0.7"), .unregistered, "远端没列的空档仍按未登记")
    XCTAssertEqual(merged.status(for: "v3.0.12"), .newerThanRegistry)

    XCTAssertEqual(merged.minimumVersion, builtIn.minimumVersion, "远端不能降低最早支持版本")
    XCTAssertEqual(merged.status(for: "v3.0.3"), .belowMinimum, "设置页要和首页“版本过低”弹窗一致")
    XCTAssertEqual(builtIn.status(for: "v3.0.5"), .unregistered, "内置登记表不能被改动")

    XCTAssertEqual(CompatibilityManifest.displayRegistry(adding: [], to: builtIn), builtIn)
    XCTAssertEqual(
      CompatibilityManifest.displayRegistry(
        adding: ["v3.0.3"].compactMap { MoviePilotVersion($0) }, to: builtIn),
      builtIn,
      "低于最早支持版本的号不生效")
  }
}

@MainActor
final class CompatibilityManifestServiceTests: XCTestCase {
  func testRefreshCachesDocumentAndThrottles() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = ManifestCallCounter()
    let data = ManifestFixture.document([
      (ManifestFixture.appSegment, ["v3.2.15", "v3.2.16"])
    ])
    let service = CompatibilityManifestService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return .document(data)
      })

    XCTAssertTrue(service.cachedVersions(appVersion: ManifestFixture.appVersion).isEmpty)

    let first = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(first.map(\.description), ["v3.2.15", "v3.2.16"])
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(
      service.cachedVersions(appVersion: ManifestFixture.appVersion).map(\.description),
      ["v3.2.15", "v3.2.16"])

    let throttled = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(throttled.count, 2)
    XCTAssertEqual(counter.count, 1, "节流期内不得重复请求")

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval + 1)
    _ = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(counter.count, 2, "超过间隔后重新请求")
  }

  func testRemoteSegmentReplacesCacheAndMissingSegmentKeepsIt() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let appVersion = ManifestFixture.appVersion
    func refresh(_ data: Data) async -> [String] {
      clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval + 1)
      let service = CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { .document(data) })
      return await service.refreshIfNeeded(appVersion: appVersion).map(\.description)
    }
    func cached() -> [String] {
      CompatibilityManifestService(defaults: defaults)
        .cachedVersions(appVersion: appVersion).map(\.description)
    }

    let first = await refresh(
      ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.16", "v3.2.17"])]))
    XCTAssertEqual(first, ["v3.2.16", "v3.2.17"])

    let broken = await refresh(Data("not json".utf8))
    XCTAssertEqual(broken, ["v3.2.16", "v3.2.17"], "坏数据不能覆盖已生效的缓存")

    // 远端清理掉本机 TV 版本的段：已经拉取过的结果继续保留。
    let removed = await refresh(ManifestFixture.document([("1.0", ["v3.2.18"])]))
    XCTAssertEqual(removed, ["v3.2.16", "v3.2.17"], "远端删段不影响已拉取的客户端")
    XCTAssertEqual(cached(), ["v3.2.16", "v3.2.17"])

    // 远端还有本段但删掉了 v3.2.17：撤销错误登记，本机结果跟着变。
    let revoked = await refresh(
      ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.16"])]))
    XCTAssertEqual(revoked, ["v3.2.16"])
    XCTAssertEqual(cached(), ["v3.2.16"])

    // 数组清空：全部撤销，回到内置登记表。
    let revokedAll = await refresh(ManifestFixture.document([(ManifestFixture.appSegment, [])]))
    XCTAssertEqual(revokedAll, [])
    XCTAssertEqual(cached(), [])

    let readded = await refresh(
      ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.16", "v3.2.18"])]))
    XCTAssertEqual(readded, ["v3.2.16", "v3.2.18"])
  }

  func testRemovedExactSegmentDoesNotBringBackRevokedVersionFromFallback() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let date = Date(timeIntervalSince1970: 1_800_000_000)
    let beforePruning = ManifestFixture.document([("0.99", ["v3.2.16"]), ("0.99.1", [])])
    let first = CompatibilityManifestService(defaults: defaults, now: { date }, fetch: { .document(beforePruning) })
    let revoked = await first.refreshIfNeeded(appVersion: "v0.99.1")
    let fallback = await first.refreshIfNeeded(appVersion: "v0.99.2")
    XCTAssertTrue(revoked.isEmpty)
    XCTAssertEqual(fallback.map(\.description), ["v3.2.16"])

    let pruned = ManifestFixture.document([("0.99.x", ["v3.2.16", "v3.2.17"])])
    let later = CompatibilityManifestService(
      defaults: defaults, now: { date.addingTimeInterval(VersionCheckSchedule.regularInterval) }, fetch: { .document(pruned) })
    let exactWasPruned = await later.refreshIfNeeded(appVersion: "v0.99.1")
    let refreshedFallback = await later.refreshIfNeeded(appVersion: "v0.99.2")
    XCTAssertTrue(exactWasPruned.isEmpty, "删掉精确段不能恢复已撤销的版本")
    XCTAssertTrue(later.cachedVersions(appVersion: "v0.99.1").isEmpty)
    XCTAssertEqual(refreshedFallback.map(\.description), ["v3.2.16", "v3.2.17"])
  }

  func testLegacyCacheKeepsRevocationAndRetriesMalformedResponseEarly() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data(#"{"0.99.1":[],"0.99.2":["v3.2.14"]}"#.utf8), forKey: "compatibilityManifestVersionsByTVVersion")

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let malformed = Data("not json".utf8)
    let failure = CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { .document(malformed) })
    let cachedOnFailure = await failure.refreshIfNeeded(appVersion: "v0.99.2")
    XCTAssertEqual(cachedOnFailure.map(\.description), ["v3.2.14"])

    let newDocument = ManifestFixture.document([("0.99", ["v3.2.16"]), ("0.99.2", ["v3.2.15"])])
    let retry = CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { .document(newDocument) })
    clock = clock.addingTimeInterval(60 * 60 - 1)
    let stillCached = await retry.refreshIfNeeded(appVersion: "v0.99.2")
    XCTAssertEqual(stillCached.map(\.description), ["v3.2.14"])

    clock = clock.addingTimeInterval(1)
    let newExact = await retry.refreshIfNeeded(appVersion: "v0.99.2")
    XCTAssertEqual(newExact.map(\.description), ["v3.2.15"])
    let legacyRevoked = await retry.refreshIfNeeded(appVersion: "v0.99.1")
    XCTAssertTrue(legacyRevoked.isEmpty, "迁移后保留旧缓存中的显式撤销")
  }

  func testMissingManifestKeepsCachedVersionsAndWaitsRegularInterval() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = ManifestCallCounter()
    let initial = ManifestFixture.document([("0.99.1", ["v3.2.14"])])
    let updated = ManifestFixture.document([("0.99.1", ["v3.2.15"])])
    let service = CompatibilityManifestService(defaults: defaults, now: { clock }) {
      switch counter.increment() {
      case 1: return .init(data: initial, statusCode: 200)
      case 2: return .init(data: Data(), statusCode: 404)
      default: return .init(data: updated, statusCode: 200)
      }
    }
    let first = await service.refreshIfNeeded(appVersion: "v0.99.1")
    XCTAssertEqual(first.map(\.description), ["v3.2.14"])

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    let missing = await service.refreshIfNeeded(appVersion: "v0.99.1")
    XCTAssertEqual(missing, first)
    XCTAssertEqual(service.cachedVersions(appVersion: "v0.99.1"), first)

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval - 1)
    let throttled = await service.refreshIfNeeded(appVersion: "v0.99.1")
    XCTAssertEqual(throttled, first)
    XCTAssertEqual(counter.count, 2)

    clock = clock.addingTimeInterval(1)
    let refreshed = await service.refreshIfNeeded(appVersion: "v0.99.1")
    XCTAssertEqual(refreshed.map(\.description), ["v3.2.15"])
    XCTAssertEqual(counter.count, 3)
  }

  func testThrottleIsTrackedPerTVVersion() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = ManifestCallCounter()
    let data = ManifestFixture.document([
      ("0.98.3", ["v3.2.14"]), ("0.98.4", ["v3.2.15"]),
    ])
    let service = CompatibilityManifestService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return .document(data)
      })

    let old = await service.refreshIfNeeded(appVersion: "0.98.3")
    XCTAssertEqual(old.map(\.description), ["v3.2.14"])

    // 刚升级 App：新版本那份还是空的，不能被旧版本刚拉过的时间挡住。
    let upgraded = await service.refreshIfNeeded(appVersion: "0.98.4")
    XCTAssertEqual(upgraded.map(\.description), ["v3.2.15"])
    XCTAssertEqual(counter.count, 2)

    _ = await service.refreshIfNeeded(appVersion: "0.98.4")
    XCTAssertEqual(counter.count, 2, "同一 TV 版本仍按常规间隔节流")
  }

  func testThrottleRechecksWhenClockRolledBack() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let data = ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.15"])])
    let first = CompatibilityManifestService(defaults: defaults, now: { base }, fetch: { .document(data) })
    _ = await first.refreshIfNeeded(appVersion: ManifestFixture.appVersion)

    let counter = ManifestCallCounter()
    let rolledBack = CompatibilityManifestService(
      defaults: defaults,
      now: { base.addingTimeInterval(-3600) },
      fetch: {
        _ = counter.increment()
        return .document(data)
      })
    _ = await rolledBack.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(counter.count, 1, "设备时钟被往回调后应重新检查，不能一直卡在节流里")
  }

  func testInFlightRequestsAreCoalesced() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let gate = ManifestFetchGate()
    let counter = ManifestCallCounter()
    let data = ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.15"])])
    let first = CompatibilityManifestService(
      defaults: defaults,
      fetch: {
        _ = counter.increment()
        await gate.wait()
        return .document(data)
      })
    let inFlight = Task { await first.refreshIfNeeded(appVersion: ManifestFixture.appVersion) }

    var waited = 0
    while counter.count == 0, waited < 200 {
      try await Task.sleep(for: .milliseconds(5))
      waited += 1
    }
    XCTAssertEqual(counter.count, 1, "第一次请求应已进入网络阶段")

    let rebuiltCounter = ManifestCallCounter()
    let rebuilt = CompatibilityManifestService(
      defaults: defaults,
      fetch: {
        _ = rebuiltCounter.increment()
        return .document(data)
      })
    let rebuiltTask = Task {
      await rebuilt.refreshIfNeeded(appVersion: String(ManifestFixture.appVersion.dropFirst()))
    }
    try await Task.sleep(for: .milliseconds(50))

    await gate.open()
    let value = await rebuiltTask.value
    _ = await inFlight.value

    XCTAssertEqual(value.map(\.description), ["v3.2.15"])
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(rebuiltCounter.count, 0, "重建的设置页应复用同一在途请求")
  }

  func testSystemViewModelUsesRemoteVersionsAndRestoresStatusAfterRevocation() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let latest = BackendCompatibilityRegistry.current.latestVersion
    let firstRemote = "v\(latest.major).\(latest.minor).\(latest.patch + 1)"
    let secondRemote = "v\(latest.major).\(latest.minor).\(latest.patch + 2)"
    let undetermined = "v\(latest.major).\(latest.minor).\(latest.patch + 3)"
    let data = ManifestFixture.document([(ManifestFixture.appSegment, [firstRemote, secondRemote])])
    let empty = ManifestFixture.document([(ManifestFixture.appSegment, [])])
    let calls = ManifestCallCounter()
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let manifest = CompatibilityManifestService(defaults: defaults, now: { clock }) {
      .document(calls.increment() == 1 ? data : empty)
    }
    let model = SystemViewModel(
      apiService: service,
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { .failed }),
      manifestService: manifest)

    model.backendVersion = firstRemote
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, latest.description)
    XCTAssertNotNil(model.backendVersionStatusLine)

    await model.checkCompatibilityManifestIfNeeded()

    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, secondRemote)
    XCTAssertNil(model.backendVersionStatusLine)

    model.backendVersion = secondRemote
    XCTAssertNil(model.backendVersionStatusLine)
    model.backendVersion = undetermined
    XCTAssertNotNil(model.backendVersionStatusLine)

    model.backendVersion = firstRemote
    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    await model.checkCompatibilityManifestIfNeeded()
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, latest.description)
    XCTAssertNotNil(model.backendVersionStatusLine, "撤销远端登记后恢复提示")

    XCTAssertEqual(BackendCompatibilityRegistry.current.status(for: firstRemote), .newerThanRegistry)
    XCTAssertNil(BackendVersionWarning(backendVersion: firstRemote, registry: .current))
  }
}

private enum ManifestFixture {
  static var appVersion: String { AppVersionInfo.currentAppVersion() }

  static var appSegment: String {
    String(appVersion.dropFirst())
  }

  static func versions(from data: Data, appVersion: String) -> [MoviePilotVersion]? {
    guard let document = CompatibilityManifest.supportedDocument(from: data),
      let version = CompatibilityManifest.TVVersion(appVersion: appVersion)
    else { return nil }
    return CompatibilityManifest.matchingSegment(in: document, appVersion: version)?.segment.versions
  }

  static func document(_ segments: [(String, [String])]) -> Data {
    let entries = segments
      .map { segment in
        let versions = segment.1.map { #""\#($0)""# }.joined(separator: ",")
        return #"{"tvVersion":"\#(segment.0)","compatibleMoviePilotVersions":[\#(versions)]}"#
      }
      .joined(separator: ",")
    return Data(#"{"segments":[\#(entries)]}"#.utf8)
  }
}

private actor ManifestFetchGate {
  private var opened = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if opened { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func open() {
    opened = true
    waiters.forEach { $0.resume() }
    waiters.removeAll()
  }
}

private final class ManifestCallCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  @discardableResult
  func increment() -> Int {
    lock.lock()
    defer { lock.unlock() }
    value += 1
    return value
  }

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}
