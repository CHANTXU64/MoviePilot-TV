import XCTest

@testable import MoviePilot_TV

final class CompatibilityManifestTests: XCTestCase {
  func testSegmentMatchReturnsAllVerifiedVersions() {
    let data = ManifestFixture.document([("0.99", ["v3.2.15", "v3.2.16", "v3.2.17"])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.1")?.map(\.description),
      ["v3.2.15", "v3.2.16", "v3.2.17"])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: " 0.99.7 \n")?.count, 3)
  }

  func testExactTVVersionWinsOverSegment() {
    let data = ManifestFixture.document([("0.99", ["v3.2.15"]), ("0.99.1", ["v3.2.16"])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.1")?.map(\.description),
      ["v3.2.16"])
    // 精确段只覆盖自己，其他补丁号仍用版本段。
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.2")?.map(\.description),
      ["v3.2.15"])
  }

  func testOtherTVSegmentsAreIgnored() {
    let data = ManifestFixture.document([("0.98", ["v3.2.15"]), ("1.0", ["v3.2.16"])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.1")?.isEmpty, true)
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "v1.0.0")?.map(\.description),
      ["v3.2.16"])
  }

  func testWildcardAndSuffixedTVVersionsMatchNumericSegment() {
    let data = ManifestFixture.document([("v0.99.x", ["v3.2.15"])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "0.99.3")?.map(\.description),
      ["v3.2.15"])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: data, appVersion: "0.99.3-beta")?.map(\.description),
      ["v3.2.15"])
    XCTAssertNil(CompatibilityManifest.matchRank("0.99.x.y", appVersion: "0.99.3"))
    XCTAssertNil(CompatibilityManifest.matchRank("abc", appVersion: "0.99.3"))
  }

  func testInvalidVersionEntryRejectsWholeDocument() {
    let data = ManifestFixture.document([("0.99", ["v3.2.15", "latest"])])
    XCTAssertNil(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.1"),
      "任一条版本号非法就整份作废，不能带半份数据展示")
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
      XCTAssertNil(CompatibilityManifest.versions(from: data, appVersion: "v0.99.1"))
    }

    // 合法文档但没有匹配段：返回空数组，不能当成坏文档。
    let unmatched = ManifestFixture.document([("abc", ["v3.2.15"])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: unmatched, appVersion: "v0.99.1")?.isEmpty, true)
  }

  func testDisplayRegistryAddsOnlyNewerVersions() {
    let current = BackendCompatibilityRegistry.current
    let merged = CompatibilityManifest.displayRegistry(
      adding: ["v3.2.14", "v3.2.15", "v3.2.16"].compactMap { MoviePilotVersion($0) },
      to: current)

    XCTAssertEqual(merged.latestVersion.description, "v3.2.16")
    XCTAssertEqual(merged.minimumVersion, current.minimumVersion)
    XCTAssertEqual(merged.status(for: "v3.2.15"), .registered)
    XCTAssertEqual(merged.status(for: "v3.2.16"), .registered)
    XCTAssertEqual(current.status(for: "v3.2.16"), .newerThanRegistry, "内置登记表不能被改动")

    XCTAssertEqual(CompatibilityManifest.displayRegistry(adding: [], to: current), current)
    XCTAssertEqual(
      CompatibilityManifest.displayRegistry(
        adding: ["v3.2.14"].compactMap { MoviePilotVersion($0) }, to: current),
      current,
      "不高于内置上限的版本不生效")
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
        return data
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

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    _ = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(counter.count, 2, "超过间隔后重新请求")
  }

  func testCacheKeepsSeenVersionsAndBadManifestDoesNotReplaceIt() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let appVersion = ManifestFixture.appVersion
    func service(_ data: Data) -> CompatibilityManifestService {
      CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { data })
    }

    let first = service(ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.17"])]))
    let firstValue = await first.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(firstValue.map(\.description), ["v3.2.17"])

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let broken = service(Data("not json".utf8))
    let brokenValue = await broken.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(brokenValue.map(\.description), ["v3.2.17"], "坏数据不能覆盖已生效的缓存")

    // 远端删掉了本机 TV 版本段：已经拉取过的结果必须继续保留。
    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let removedSegment = service(
      ManifestFixture.document([("1.0", ["v3.2.18"])]))
    let removedValue = await removedSegment.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(removedValue.map(\.description), ["v3.2.17"], "远端删段不影响已拉取的客户端")

    // 永久累积：远端以后给更低或只给一个版本，也不能让已经见过的版本消失。
    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let lower = service(ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.16"])]))
    let lowerValue = await lower.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(lowerValue.map(\.description), ["v3.2.16", "v3.2.17"])

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let higher = service(
      ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.18"])]))
    let higherValue = await higher.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(higherValue.map(\.description), ["v3.2.16", "v3.2.17", "v3.2.18"])
    XCTAssertEqual(
      higher.cachedVersions(appVersion: appVersion).map(\.description),
      ["v3.2.16", "v3.2.17", "v3.2.18"])
  }

  func testThrottleRechecksWhenClockRolledBack() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let data = ManifestFixture.document([(ManifestFixture.appSegment, ["v3.2.15"])])
    let first = CompatibilityManifestService(defaults: defaults, now: { base }, fetch: { data })
    _ = await first.refreshIfNeeded(appVersion: ManifestFixture.appVersion)

    let counter = ManifestCallCounter()
    let rolledBack = CompatibilityManifestService(
      defaults: defaults,
      now: { base.addingTimeInterval(-3600) },
      fetch: {
        _ = counter.increment()
        return data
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
        return data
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
        return data
      })
    let rebuiltTask = Task {
      await rebuilt.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    }
    try await Task.sleep(for: .milliseconds(50))

    await gate.open()
    let value = await rebuiltTask.value
    _ = await inFlight.value

    XCTAssertEqual(value.map(\.description), ["v3.2.15"])
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(rebuiltCounter.count, 0, "重建的设置页应复用同一在途请求")
  }

  func testSystemViewModelUsesRemoteVersionsForRowAndStatus() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let data = ManifestFixture.document([
      (ManifestFixture.appSegment, ["v3.2.15", "v3.2.16"])
    ])
    let model = SystemViewModel(
      apiService: service,
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { nil }),
      manifestService: CompatibilityManifestService(defaults: defaults, fetch: { data }))

    model.backendVersion = "v3.2.15"
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.2.14", "拉取前用内置登记表")
    XCTAssertNotNil(model.backendVersionStatusLine, "未登记前应提示可能不兼容")

    await model.checkCompatibilityManifestIfNeeded()

    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.2.16", "设置页那行跟着远端清单更新")
    XCTAssertNil(model.backendVersionStatusLine, "远端已验证的版本不再显示未验证状态")

    // 数组中以前验证过的版本也要保留，不能因为登记了新版本就退回去。
    model.backendVersion = "v3.2.16"
    XCTAssertNil(model.backendVersionStatusLine)

    // 数组以外的中间版本仍按未登记显示。
    model.backendVersion = "v3.2.17"
    XCTAssertNotNil(model.backendVersionStatusLine)

    // 只影响展示：内置登记表和功能判断都不能被远端清单改写。
    XCTAssertEqual(
      BackendCompatibilityRegistry.current.status(for: "v3.2.16"), .newerThanRegistry)
    XCTAssertNil(
      BackendVersionWarning(
        backendVersion: "v3.2.16", registry: BackendCompatibilityRegistry.current))
  }
}

private enum ManifestFixture {
  static var appVersion: String { AppVersionInfo.currentAppVersion() }

  static var appSegment: String {
    let components = CompatibilityManifest.numericComponents(appVersion) ?? [0, 0]
    return components.prefix(2).map { String($0) }.joined(separator: ".")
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
