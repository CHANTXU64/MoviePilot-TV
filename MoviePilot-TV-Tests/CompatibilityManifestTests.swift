import Combine
import SwiftUI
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
  private func makeService(
    defaults: UserDefaults, now: @escaping () -> Date = { Date() },
    fetch: @escaping @Sendable () async -> CompatibilityManifestFetchResult = { .failed }
  ) -> AppUpdateService {
    AppUpdateService(defaults: defaults, now: now, fetchManifest: fetch, fetchRelease: { .noRelease })
  }

  func testIncompatibleThresholdMatchesExactTVVersionAndCanBeRevoked() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    func refresh(_ field: String, tv: String = "v0.99.1") async -> CompatibilityManifest.Snapshot {
      clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
      let data = Data("""
        {"segments":[
          {"tvVersion":"0.99", "compatibleMoviePilotVersions":["v3.2.16"]},
          {"tvVersion":"0.99.1", "compatibleMoviePilotVersions":["v3.2.17"]\(field)}
        ]}
        """.utf8)
      let service = makeService(defaults: defaults, now: { clock }) { .document(data) }
      return await service.refreshIfNeeded(appVersion: tv).compatibility
    }

    let threshold = #","incompatibleMoviePilotFrom":"v3.2.18-1""#
    let first = await refresh(threshold)
    XCTAssertFalse(first.isIncompatible(try XCTUnwrap(MoviePilotVersion("v3.2.18"))))
    for version in ["v3.2.18-1", "3.2.18-2", "v3.2.19", "v4.0.0"] {
      XCTAssertTrue(first.isIncompatible(try XCTUnwrap(MoviePilotVersion(version))))
    }
    let restored = makeService(defaults: defaults).cachedSnapshot(appVersion: "0.99.1").compatibility
    XCTAssertEqual(restored, first)
    let otherApp = await refresh(threshold, tv: "0.99.2")
    XCTAssertNil(otherApp.incompatibleFrom)
    let malformed = await refresh(#","incompatibleMoviePilotFrom":"v3.2.18-beta""#)
    XCTAssertEqual(malformed, first)
    let contradictory = await refresh(#","incompatibleMoviePilotFrom":"v3.2.17""#)
    XCTAssertEqual(contradictory, first)
    let cleared = await refresh(#","incompatibleMoviePilotFrom":null"#)
    XCTAssertNil(cleared.incompatibleFrom)
    XCTAssertEqual(cleared.versions, first.versions)
    _ = await refresh(threshold)
    let removed = await refresh("")
    XCTAssertNil(removed.incompatibleFrom)
    XCTAssertEqual(removed, makeService(defaults: defaults).cachedSnapshot(appVersion: "v0.99.1").compatibility)
  }

  func testOldSegmentCacheHasNoIncompatibilityThreshold() throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data(#"{"0.99.1":{"versions":["v3.2.16"],"wasExactMatch":true}}"#.utf8),
      forKey: "compatibilityManifestSegmentsByTVVersion")
    let restored = makeService(defaults: defaults).cachedSnapshot(appVersion: "v0.99.1").compatibility
    XCTAssertEqual(restored.versions.map(\.description), ["v3.2.16"])
    XCTAssertNil(restored.incompatibleFrom)
  }

  func testSettingsReflectsThresholdEditsEvenWhenVerifiedListIsUnchanged() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let rule = Data("""
      {"segments":[{"tvVersion":"\(ManifestFixture.appSegment)","compatibleMoviePilotVersions":[],
        "incompatibleMoviePilotFrom":"v99.0.0"}]}
      """.utf8)
    let cleared = ManifestFixture.document([(ManifestFixture.appSegment, [])])
    let calls = ManifestCallCounter()
    let service = AppUpdateService(defaults: defaults, now: { clock },
      fetchManifest: { .document(calls.increment() == 1 ? rule : cleared) },
      fetchRelease: { .installable("v999.0.0") })
    let client = APIService.isolatedTestingInstance()
    let settings = SystemViewModel(apiService: client, appUpdateService: service)
    client.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v99.0.0")
    let unverified = try XCTUnwrap(settings.backendVersionStatusLine)
    XCTAssertFalse(unverified.isIncompatible)
    await settings.checkVersionsIfNeeded()
    let incompatible = SystemViewModel.StatusLine(
      text: "当前连接的 MoviePilot v99.0.0 与此版本的 MoviePilot-TV 不兼容", isIncompatible: true)
    let download = SystemViewModel.StatusLine(text: "有新版本 v999.0.0，请在原安装渠道查看更新", isIncompatible: false)
    XCTAssertEqual(settings.versionStatusLines, [incompatible, download])
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    await settings.checkVersionsIfNeeded()
    XCTAssertEqual(settings.versionStatusLines, [unverified, download])
  }

  func testRefreshCachesDocumentAndThrottles() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = ManifestCallCounter()
    let data = ManifestFixture.document([
      (ManifestFixture.appSegment, ["v3.2.15", "v3.2.16"])
    ])
    let service = makeService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return .document(data)
      })

    XCTAssertTrue(service.cachedSnapshot(appVersion: ManifestFixture.appVersion).compatibility.versions.isEmpty)

    let first = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion).compatibility
    XCTAssertEqual(first.versions.map(\.description), ["v3.2.15", "v3.2.16"])
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(
      service.cachedSnapshot(appVersion: ManifestFixture.appVersion).compatibility.versions.map(\.description),
      ["v3.2.15", "v3.2.16"])

    let throttled = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion).compatibility
    XCTAssertEqual(throttled.versions.count, 2)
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
      let service = makeService(defaults: defaults, now: { clock }, fetch: { .document(data) })
      return await service.refreshIfNeeded(appVersion: appVersion).compatibility.versions.map(\.description)
    }
    func cached() -> [String] {
      makeService(defaults: defaults)
        .cachedSnapshot(appVersion: appVersion).compatibility.versions.map(\.description)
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
    let first = makeService(defaults: defaults, now: { date }, fetch: { .document(beforePruning) })
    let revoked = await first.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    let fallback = await first.refreshIfNeeded(appVersion: "v0.99.2").compatibility
    XCTAssertTrue(revoked.versions.isEmpty)
    XCTAssertEqual(fallback.versions.map(\.description), ["v3.2.16"])

    let pruned = ManifestFixture.document([("0.99.x", ["v3.2.16", "v3.2.17"])])
    let later = makeService(
      defaults: defaults, now: { date.addingTimeInterval(VersionCheckSchedule.regularInterval) }, fetch: { .document(pruned) })
    let exactWasPruned = await later.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    let refreshedFallback = await later.refreshIfNeeded(appVersion: "v0.99.2").compatibility
    XCTAssertTrue(exactWasPruned.versions.isEmpty, "删掉精确段不能恢复已撤销的版本")
    XCTAssertTrue(later.cachedSnapshot(appVersion: "v0.99.1").compatibility.versions.isEmpty)
    XCTAssertEqual(refreshedFallback.versions.map(\.description), ["v3.2.16", "v3.2.17"])
  }

  func testLegacyCacheKeepsRevocationAndRetriesMalformedResponseEarly() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data(#"{"0.99.1":[],"0.99.2":["v3.2.14"]}"#.utf8), forKey: "compatibilityManifestVersionsByTVVersion")

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let malformed = Data("not json".utf8)
    let failure = makeService(defaults: defaults, now: { clock }, fetch: { .document(malformed) })
    let cachedOnFailure = await failure.refreshIfNeeded(appVersion: "v0.99.2").compatibility
    XCTAssertEqual(cachedOnFailure.versions.map(\.description), ["v3.2.14"])

    let newDocument = ManifestFixture.document([("0.99", ["v3.2.16"]), ("0.99.2", ["v3.2.15"])])
    let retry = makeService(defaults: defaults, now: { clock }, fetch: { .document(newDocument) })
    clock = clock.addingTimeInterval(60 * 60 - 1)
    let stillCached = await retry.refreshIfNeeded(appVersion: "v0.99.2").compatibility
    XCTAssertEqual(stillCached.versions.map(\.description), ["v3.2.14"])

    clock = clock.addingTimeInterval(1)
    let newExact = await retry.refreshIfNeeded(appVersion: "v0.99.2").compatibility
    XCTAssertEqual(newExact.versions.map(\.description), ["v3.2.15"])
    let legacyRevoked = await retry.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    XCTAssertTrue(legacyRevoked.versions.isEmpty, "迁移后保留旧缓存中的显式撤销")
  }

  func testMissingManifestKeepsCachedVersionsAndWaitsRegularInterval() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = ManifestCallCounter()
    let initial = ManifestFixture.document([("0.99.1", ["v3.2.14"])])
    let updated = ManifestFixture.document([("0.99.1", ["v3.2.15"])])
    let service = makeService(defaults: defaults, now: { clock }) {
      switch counter.increment() {
      case 1: return .init(data: initial, statusCode: 200)
      case 2: return .init(data: Data(), statusCode: 404)
      default: return .init(data: updated, statusCode: 200)
      }
    }
    let first = await service.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    XCTAssertEqual(first.versions.map(\.description), ["v3.2.14"])

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    let missing = await service.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    XCTAssertEqual(missing, first)
    XCTAssertEqual(service.cachedSnapshot(appVersion: "v0.99.1").compatibility, first)

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval - 1)
    let throttled = await service.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    XCTAssertEqual(throttled, first)
    XCTAssertEqual(counter.count, 2)

    clock = clock.addingTimeInterval(1)
    let refreshed = await service.refreshIfNeeded(appVersion: "v0.99.1").compatibility
    XCTAssertEqual(refreshed.versions.map(\.description), ["v3.2.15"])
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
    let service = makeService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return .document(data)
      })

    let old = await service.refreshIfNeeded(appVersion: "0.98.3").compatibility
    XCTAssertEqual(old.versions.map(\.description), ["v3.2.14"])

    // 刚升级 App：新版本那份还是空的，不能被旧版本刚拉过的时间挡住。
    let upgraded = await service.refreshIfNeeded(appVersion: "0.98.4").compatibility
    XCTAssertEqual(upgraded.versions.map(\.description), ["v3.2.15"])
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
    let first = makeService(defaults: defaults, now: { base }, fetch: { .document(data) })
    _ = await first.refreshIfNeeded(appVersion: ManifestFixture.appVersion)

    let counter = ManifestCallCounter()
    let rolledBack = makeService(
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
    let first = makeService(
      defaults: defaults,
      fetch: {
        _ = counter.increment()
        await gate.wait()
        return .document(data)
      })
    let inFlight = Task { await first.refreshIfNeeded(appVersion: ManifestFixture.appVersion).compatibility }

    var waited = 0
    while counter.count == 0, waited < 200 {
      try await Task.sleep(for: .milliseconds(5))
      waited += 1
    }
    XCTAssertEqual(counter.count, 1, "第一次请求应已进入网络阶段")

    let rebuiltCounter = ManifestCallCounter()
    let rebuilt = makeService(
      defaults: defaults,
      fetch: {
        _ = rebuiltCounter.increment()
        return .document(data)
      })
    let rebuiltTask = Task {
      await rebuilt.refreshIfNeeded(appVersion: String(ManifestFixture.appVersion.dropFirst())).compatibility
    }
    try await Task.sleep(for: .milliseconds(50))

    await gate.open()
    let value = await rebuiltTask.value
    _ = await inFlight.value

    XCTAssertEqual(value.versions.map(\.description), ["v3.2.15"])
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
    let manifest = makeService(defaults: defaults, now: { clock }) {
      .document(calls.increment() == 1 ? data : empty)
    }
    let model = SystemViewModel(apiService: service, appUpdateService: manifest)

    model.backendVersion = firstRemote
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, latest.description)
    XCTAssertNotNil(model.backendVersionStatusLine)

    await model.checkVersionsIfNeeded()

    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, secondRemote)
    XCTAssertNil(model.backendVersionStatusLine)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: secondRemote, APP_EDITION: "lite")
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "Lite v3.4.0")
    XCTAssertTrue(model.backendVersionStatusLine?.text.contains("Lite") == true)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: secondRemote)
    XCTAssertNil(model.backendVersionStatusLine)
    model.backendVersion = undetermined
    XCTAssertNotNil(model.backendVersionStatusLine)

    model.backendVersion = firstRemote
    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, latest.description)
    XCTAssertNotNil(model.backendVersionStatusLine, "撤销远端登记后恢复提示")

    XCTAssertEqual(BackendCompatibilityRegistry.current.status(for: firstRemote), .newerThanRegistry)
    XCTAssertNil(BackendVersionWarning(backendVersion: firstRemote, registry: .current))
  }
}

@MainActor
final class CompatibilityUpdateNoticeTests: XCTestCase {
  private lazy var defaults: UserDefaults = {
    let suite = "CompatibilityUpdateNoticeTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    return UserDefaults(suiteName: suite)!
  }()
  private lazy var manager = APIService.testingInstance(defaults: defaults).fixtureManager
  private var clock = Date(timeIntervalSince1970: 1_800_000_000)
  private let rule = Data("""
    {"segments":[{"tvVersion":"0.99.1","compatibleMoviePilotVersions":["v3.5.0"],
      "incompatibleMoviePilotFrom":"v3.5.2"}]}
    """.utf8)

  private func model(
    manifest: (@Sendable () async -> CompatibilityManifestFetchResult)? = nil,
    release: @escaping @Sendable () async -> AppUpdateCheckResult = { .installable("v0.99.2") }
  ) -> ContentViewModel {
    let rule = rule
    return ContentViewModel(manager: manager, warningDefaults: defaults, appVersion: "v0.99.1",
      appUpdateService: AppUpdateService(defaults: defaults, now: { self.clock },
        fetchManifest: manifest ?? { .document(rule) }, fetchRelease: release))
  }

  private func connect(_ version: String, server: String = "one") {
    let user = Token(access_token: "token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    manager.replaceSession(baseURL: "https://\(server).example.test", token: user.access_token,
      currentUser: user, username: nil, password: nil, persist: false,
      check: AccountCheck(owner: .denied(403), settings: GlobalSettings(BACKEND_VERSION: version)))
  }

  private func refresh(_ model: ContentViewModel) async throws {
    let connection = try XCTUnwrap(model.compatibilityConnection)
    await model.checkCompatibilityUpdate(for: connection)
  }

  func testUpdateNoticeFollowsEditionChangesAtSameBackendVersion() async throws {
    let root = model()
    connect("v3.5.2")
    try await refresh(root)
    let standard = try XCTUnwrap(root.compatibilityUpdateNotice)
    XCTAssertTrue(standard.message.contains("MoviePilot v3.5.2"))
    manager.current.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.5.2", APP_EDITION: "lite")
    XCTAssertNil(root.compatibilityUpdateNotice)
    await root.checkCompatibilityUpdate(for: standard.connection)
    XCTAssertNil(root.compatibilityUpdateNotice)
    try await refresh(root)
    let lite = try XCTUnwrap(root.compatibilityUpdateNotice)
    XCTAssertTrue(lite.message.contains("MoviePilot Lite v3.5.2"))
    manager.current.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.5.2")
    XCTAssertNil(root.compatibilityUpdateNotice)
    try await refresh(root)
    XCTAssertEqual(root.compatibilityUpdateNotice, standard)
  }

  func testCombinedCheckOnlyAlertsForExplicitThresholdAndNewIPA() async throws {
    let counter = ManifestCallCounter()
    let root = model(release: {
      switch counter.increment() {
      case 1: return .waitingForIPA
      case 2: return .installable("v0.99.1")
      case 3: return .installable("v0.99.2")
      default: return .noRelease
      }
    })
    connect("v3.5.1")
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "仅超过最新兼容版本不弹窗")
    XCTAssertEqual(counter.count, 1, "未命中不兼容起点时也一起检查新版")
    connect("v3.5.2")
    try await refresh(root)
    XCTAssertEqual(counter.count, 1)
    XCTAssertNil(root.compatibilityUpdateNotice, "还没有 IPA")
    clock.addTimeInterval(VersionCheckSchedule.retryInterval)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "没有更新版本")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.2")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "发布已撤下")
  }

  func testIPARetryRefreshesBothChecksBeforeRecommendingTheNewRelease() async throws {
    let initial = Data("""
      {"segments":[
        {"tvVersion":"0.99.1","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"},
        {"tvVersion":"0.99.2","compatibleMoviePilotVersions":[]}
      ]}
      """.utf8)
    let blocked = Data("""
      {"segments":[
        {"tvVersion":"0.99.1","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"},
        {"tvVersion":"0.99.2","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"}
      ]}
      """.utf8)
    let manifests = ManifestCallCounter()
    let releases = ManifestCallCounter()
    let gate = ManifestFetchGate()
    let root = model(manifest: {
      if manifests.increment() == 2 {
        await gate.wait()
        return .document(blocked)
      }
      return .document(initial)
    }, release: {
      releases.increment() == 1 ? .waitingForIPA : .installable("v0.99.2")
    })
    connect("v3.5.2")
    let settings = SystemViewModel(apiService: manager.current, versionChecks: root.versionChecks)
    try await refresh(root)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    XCTAssertNil(root.compatibilityUpdateNotice)
    clock.addTimeInterval(VersionCheckSchedule.retryInterval - 1)
    await settings.checkVersionsIfNeeded()
    XCTAssertEqual(manifests.count, 1)
    XCTAssertEqual(releases.count, 1)

    clock.addTimeInterval(1)
    let connection = try XCTUnwrap(root.compatibilityConnection)
    let globalCheck = Task { await root.checkCompatibilityUpdate(for: connection) }
    let settingsCheck = Task { await settings.checkVersionsIfNeeded() }
    let deadline = ContinuousClock.now + .seconds(2)
    while (manifests.count < 2 || releases.count < 2), ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(manifests.count, 2)
    XCTAssertEqual(releases.count, 2, "清单尚未返回时发布请求也应已发出")
    XCTAssertNil(settings.availableAppUpdateVersion, "不能先展示发布信息再等待清单")
    await gate.open()
    await globalCheck.value
    await settingsCheck.value
    XCTAssertNil(root.compatibilityUpdateNotice)
    XCTAssertNil(settings.availableAppUpdateVersion)
    XCTAssertEqual(settings.versionStatusLines.count, 1)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)

    clock.addTimeInterval(VersionCheckSchedule.regularInterval - 1)
    try await refresh(root)
    XCTAssertEqual(manifests.count, 2)
    XCTAssertEqual(releases.count, 2)
    clock.addTimeInterval(1)
    try await refresh(root)
    XCTAssertEqual(manifests.count, 3)
    XCTAssertEqual(releases.count, 3)
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.2")
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.2")
  }

  func testIncompatibleReleaseIsSkippedUntilANewerReleaseIsAvailable() async throws {
    let document = Data("""
      {"segments":[
        {"tvVersion":"0.99.1","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"},
        {"tvVersion":"v0.99.2","compatibleMoviePilotVersions":["v3.5.2"],"incompatibleMoviePilotFrom":"v3.5.2-1"},
        {"tvVersion":"0.99.3","compatibleMoviePilotVersions":["v3.6.0"]}
      ]}
      """.utf8)
    let root = model(manifest: { .document(document) })
    connect("v3.5.2")
    try await refresh(root)
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.2", "尚未达到目标版本的不兼容起点")

    connect("v3.5.2-1")
    let settings = SystemViewModel(apiService: manager.current, versionChecks: root.versionChecks)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "两个 TV 版本都不兼容时不推荐更新")
    XCTAssertEqual(settings.versionStatusLines, [
      .init(text: "当前连接的 MoviePilot v3.5.2-1 与此版本的 MoviePilot-TV 不兼容", isIncompatible: true),
    ])

    manager.logout()
    let retries = ManifestCallCounter()
    let relaunched = model(manifest: { retries.increment() == 1 ? .failed : .document(document) },
      release: { .installable("v0.99.3") })
    connect("v3.6.0")
    let reopened = SystemViewModel(apiService: manager.current, versionChecks: relaunched.versionChecks)
    try await refresh(relaunched)
    XCTAssertNil(relaunched.compatibilityUpdateNotice, "重启后仍按缓存判断目标版本")
    XCTAssertNil(reopened.availableAppUpdateVersion)
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(relaunched)
    XCTAssertNil(relaunched.compatibilityUpdateNotice, "不能用旧清单推荐新出现的发布")
    XCTAssertNil(reopened.availableAppUpdateVersion)
    clock.addTimeInterval(VersionCheckSchedule.retryInterval)
    try await refresh(relaunched)
    XCTAssertEqual(relaunched.compatibilityUpdateNotice?.updateVersion, "v0.99.3")
    XCTAssertEqual(reopened.availableAppUpdateVersion, "v0.99.3")
  }

  func testSettingsRefreshWithdrawsBlockedTargetAndExactRevocationOverridesRange() async throws {
    let initial = rule
    let calls = ManifestCallCounter()
    let root = model(manifest: {
      switch calls.increment() {
      case 1: return .document(initial)
      case 2:
        return .document(Data("""
          {"segments":[{"tvVersion":"0.99.x","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"}]}
          """.utf8))
      case 3: return .failed
      default:
        return .document(Data("""
          {"segments":[{"tvVersion":"0.99.2","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":null}]}
          """.utf8))
      }
    })
    connect("v3.5.2")
    let settings = SystemViewModel(apiService: manager.current, versionChecks: root.versionChecks)
    try await refresh(root)
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.2", "缺少目标段不推断为不兼容")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    XCTAssertNotNil(root.compatibilityUpdateNotice)
    await settings.checkVersionsIfNeeded()
    XCTAssertNil(root.compatibilityUpdateNotice, "设置页拿到新的目标限制时撤下待展示的弹窗")
    XCTAssertNil(settings.availableAppUpdateVersion)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice)
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "清单请求失败不能丢掉已知的目标限制")
    clock.addTimeInterval(VersionCheckSchedule.retryInterval)
    try await refresh(root)
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.2")
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.2")
  }

  func testInvalidOrMissingTargetKeepsBlockUntilItsThresholdIsRemoved() async throws {
    let calls = ManifestCallCounter()
    let root = model(manifest: {
      let field: String
      switch calls.increment() {
      case 1: field = #","incompatibleMoviePilotFrom":"v3.5.2""#
      case 2: field = #","incompatibleMoviePilotFrom":"v3.5.2-beta""#
      case 3: return .document(ManifestFixture.document([("0.99.1", ["v3.5.2"])]))
      default: field = ""
      }
      return .document(Data("""
        {"segments":[{"tvVersion":"0.99.2","compatibleMoviePilotVersions":[]\(field)}]}
        """.utf8))
    })
    connect("v3.5.2")
    let settings = SystemViewModel(apiService: manager.current, versionChecks: root.versionChecks)
    for _ in 0..<3 {
      try await refresh(root)
      XCTAssertNil(settings.availableAppUpdateVersion, "本机没有不兼容标记，也不能推荐明确不兼容的新版本")
      clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    }
    try await refresh(root)
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.2")
    XCTAssertNil(root.compatibilityUpdateNotice)
  }

  func testVisibleUpdateCanStillBeAcknowledgedWhenReleaseCheckExpires() async throws {
    let root = model()
    connect("v3.5.2")
    try await refresh(root)
    let presented = try XCTUnwrap(root.compatibilityUpdateNotice)
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    root.acknowledgeCompatibilityUpdate(presented)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice, "重新确认同一发布后不应再次提醒")
  }

  func testAcknowledgementIsScopedToServerBackendAndRelease() async throws {
    let root = model()
    connect("v3.5.2")
    try await refresh(root)
    let first = try XCTUnwrap(root.compatibilityUpdateNotice)
    root.acknowledgeCompatibilityUpdate(first)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice)
    manager.logout()
    let relaunched = model(release: { .installable("v0.99.3") })
    connect("3.5.2")
    try await refresh(relaunched)
    XCTAssertNil(relaunched.compatibilityUpdateNotice, "换票或重启不重复提醒")
    connect("v3.5.2", server: "two")
    try await refresh(relaunched)
    let second = try XCTUnwrap(relaunched.compatibilityUpdateNotice)
    relaunched.acknowledgeCompatibilityUpdate(first)
    XCTAssertEqual(relaunched.compatibilityUpdateNotice, second, "旧弹窗回调不应关闭另一台服务器的提示")
    connect("v3.5.2-1")
    try await refresh(relaunched)
    XCTAssertNotNil(relaunched.compatibilityUpdateNotice)
    connect("v3.5.2")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(relaunched)
    XCTAssertEqual(relaunched.compatibilityUpdateNotice?.updateVersion, "v0.99.3")
    manager.logout()
    XCTAssertNil(relaunched.compatibilityUpdateNotice)
  }

  func testUnconfirmedVersionCannotKeepAnUpdateAlert() async throws {
    let root = model()
    connect("v3.5.2")
    let client = manager.current
    let settings = SystemViewModel(apiService: client, versionChecks: root.versionChecks)
    try await refresh(root)
    XCTAssertNotNil(root.compatibilityUpdateNotice)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    try manager.acceptBaseSettings(nil, from: client, credential: client.session.credentialID)
    XCTAssertEqual(client.backendVersion.readable?.description, "v3.5.2")
    XCTAssertNil(root.compatibilityConnection)
    XCTAssertNil(root.compatibilityUpdateNotice, "上次确认的版本不能触发更新提醒")
    XCTAssertEqual(settings.backendVersionText, "v3.5.2（上次确认）")
    XCTAssertNil(settings.backendVersionStatusLine)
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.2")
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.5.2"),
      from: client, credential: client.session.credentialID)
    try await refresh(root)
    XCTAssertNotNil(root.compatibilityUpdateNotice, "重新核实后恢复提醒")
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
  }

  func testGlobalRefreshPublishesManifestAndReleaseToAlreadyOpenSettings() async throws {
    let manifestCalls = ManifestCallCounter()
    let releaseCalls = ManifestCallCounter()
    let old = ManifestFixture.document([("0.99.1", ["v3.5.0"])])
    let rule = rule
    let root = model(manifest: { .document(manifestCalls.increment() == 2 ? rule : old) }, release: {
      .installable("v0.99.\(releaseCalls.increment() + 1)")
    })
    connect("v3.2.5")
    let client = manager.current
    let settings = SystemViewModel(apiService: client, versionChecks: root.versionChecks)
    await settings.checkVersionsIfNeeded()
    XCTAssertEqual(settings.playbackSettingRows, [.versionRequirement])
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.2")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.5.2"),
      from: client, credential: client.session.credentialID)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, false)
    var changes = 0
    let observation = settings.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    try await refresh(root)
    XCTAssertGreaterThan(changes, 0, "共享结果变化时设置页也要重绘")
    XCTAssertEqual(root.compatibilityUpdateNotice?.updateVersion, "v0.99.3")
    XCTAssertEqual(settings.versionStatusLines, [
      .init(text: "当前连接的 MoviePilot v3.5.2 与此版本的 MoviePilot-TV 不兼容", isIncompatible: true),
      .init(text: "有新版本 v0.99.3，请在原安装渠道查看更新"),
    ])
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, false)
    XCTAssertEqual(settings.availableAppUpdateVersion, "v0.99.4", "撤销标记后设置页仍显示同轮检查到的新版")
    XCTAssertEqual(manifestCalls.count, 3)
    XCTAssertEqual(releaseCalls.count, manifestCalls.count)
  }

  func testExplicitIncompatibilityOverridesBuiltInLatestForDisplayUntilRevoked() async throws {
    let versions = BackendCompatibilityRegistry.current.versions
    let latest = try XCTUnwrap(versions.last)
    let previous = try XCTUnwrap(versions.dropLast().last)
    let minimum = try XCTUnwrap(versions.first)
    let calls = ManifestCallCounter()
    let root = model(manifest: {
      let threshold: String
      switch calls.increment() {
      case 1: threshold = "\"\(latest)\""
      case 2: threshold = "\"\(minimum)\""
      default: threshold = "null"
      }
      return .document(Data("""
        {"segments":[{"tvVersion":"0.99.1","compatibleMoviePilotVersions":[],
          "incompatibleMoviePilotFrom":\(threshold)}]}
        """.utf8))
    })
    connect(latest.description)
    let settings = SystemViewModel(apiService: manager.current, versionChecks: root.versionChecks)
    XCTAssertEqual(settings.latestCompatibleMoviePilotVersion, latest.description)
    try await refresh(root)
    XCTAssertEqual(settings.latestCompatibleMoviePilotVersion, previous.description)
    XCTAssertEqual(settings.backendVersionStatusLine?.isIncompatible, true)
    XCTAssertNotNil(root.compatibilityUpdateNotice)
    XCTAssertEqual(BackendCompatibilityRegistry.current.latestVersion, latest)
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertEqual(settings.latestCompatibleMoviePilotVersion, "暂无")
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertEqual(settings.latestCompatibleMoviePilotVersion, latest.description)
    XCTAssertNil(settings.backendVersionStatusLine)
    XCTAssertNil(root.compatibilityUpdateNotice)
  }

  func testLateReleaseCannotAlertAnotherSessionAndRevocationClearsPrompt() async throws {
    let gate = ManifestFetchGate()
    let calls = ManifestCallCounter()
    let rule = rule
    let revoked = ManifestFixture.document([("0.99.1", ["v3.5.0"])])
    let manifestCalls = ManifestCallCounter()
    let root = model(manifest: { .document(manifestCalls.increment() == 1 ? rule : revoked) }, release: {
      calls.increment()
      await gate.wait()
      return .installable("v0.99.2")
    })
    connect("v3.5.2")
    let connection = try XCTUnwrap(root.compatibilityConnection)
    let checking = Task { await root.checkCompatibilityUpdate(for: connection) }
    let deadline = ContinuousClock.now + .seconds(2)
    while calls.count == 0, ContinuousClock.now < deadline { await Task.yield() }
    XCTAssertEqual(calls.count, 1)
    connect("v3.5.2-beta", server: "two")
    XCTAssertNil(root.compatibilityConnection)
    connect("v3.5.2")
    await gate.open()
    await checking.value
    XCTAssertNil(root.compatibilityUpdateNotice)
    try await refresh(root)
    XCTAssertNotNil(root.compatibilityUpdateNotice)
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    try await refresh(root)
    XCTAssertNil(root.compatibilityUpdateNotice)
    XCTAssertEqual(calls.count, 2, "撤销起点的这一轮也会一起检查发布")
  }

  func testRootPresentsAwayFromSettingsAndWithdrawsOnBackendChange() async throws {
    let releases = ManifestCallCounter()
    let root = model(release: { .installable(releases.increment() == 1 ? "v0.99.2" : "v0.99.3") })
    let host = UIHostingController(rootView: Color.clear
      .modifier(SessionAlerts(viewModel: root))
      .environment(\.scenePhase, .active))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func waitForAlert(containing message: String) async throws -> UIAlertController {
      let deadline = ContinuousClock.now + .seconds(5)
      while ContinuousClock.now < deadline {
        if let alert = host.presentedViewController as? UIAlertController,
          !alert.isBeingPresented, !alert.isBeingDismissed,
          alert.message?.contains(message) == true
        {
          return alert
        }
        try await Task.sleep(for: .milliseconds(30))
      }
      XCTFail("未收到包含「\(message)」的弹窗，当前标题为 \(host.presentedViewController?.title ?? "无")")
      throw URLError(.timedOut)
    }
    connect("v3.5.2")
    XCTAssertEqual(root.selectedTab, .home)
    let alert = try await waitForAlert(containing: "MoviePilot-TV v0.99.2")
    XCTAssertEqual(alert.title, "建议更新 MoviePilot-TV")
    XCTAssertTrue(alert.message?.contains("MoviePilot v3.5.2") == true)
    XCTAssertTrue(alert.message?.contains("请在原安装渠道查看更新") == true)
    XCTAssertFalse(alert.message?.contains("GitHub") == true)
    XCTAssertEqual(alert.actions.map(\.title), ["知道了"])
    root.acknowledgeCompatibilityUpdate(try XCTUnwrap(root.compatibilityUpdateNotice))
    clock.addTimeInterval(VersionCheckSchedule.regularInterval)
    root.selectedTab = .recommend
    _ = try await waitForAlert(containing: "MoviePilot-TV v0.99.3")
    XCTAssertEqual(releases.count, 2)
    try manager.acceptBaseSettings(GlobalSettings(BACKEND_VERSION: "v3.5.1"),
      from: manager.current, credential: manager.session.credentialID)
    // 更新后端版本时会保存会话。测试钥匙串不可写，更新提醒撤下后应轮到凭据保存提示。
    XCTAssertNil(root.compatibilityUpdateNotice)
    let consent = try XCTUnwrap(manager.pendingPlaintextConsent)
    let next = try await waitForAlert(containing: "钥匙串不可用")
    XCTAssertEqual(next.title, "允许明文保存登录信息吗？")
    manager.respondToPlaintextConsent(consent, allow: false)
    let closing = ContinuousClock.now + .seconds(5)
    while host.presentedViewController != nil, ContinuousClock.now < closing {
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTAssertNil(host.presentedViewController)
    XCTAssertNil(root.compatibilityUpdateNotice)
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
    return CompatibilityManifest.matchingSegment(in: document, appVersion: version)?.segment.snapshot?.versions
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
