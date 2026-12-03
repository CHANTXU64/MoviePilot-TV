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
    XCTAssertNil(
      CompatibilityManifest.versions(from: data, appVersion: "v0.99.1"),
      "没有本机 TV 版本的段时不能替换本机结果")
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

    // 合法文档但没有匹配段：同样不能替换本机结果。
    let unmatched = ManifestFixture.document([("abc", ["v3.2.15"])])
    XCTAssertNil(CompatibilityManifest.versions(from: unmatched, appVersion: "v0.99.1"))

    // 有匹配段但数组为空：表示全部撤销，必须和“没有匹配段”区分开。
    let revokedAll = ManifestFixture.document([("0.99", [])])
    XCTAssertEqual(
      CompatibilityManifest.versions(from: revokedAll, appVersion: "v0.99.1")?.isEmpty, true)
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

  func testRemoteSegmentReplacesCacheAndMissingSegmentKeepsIt() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let appVersion = ManifestFixture.appVersion
    func refresh(_ data: Data) async -> [String] {
      clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
      let service = CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { data })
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
        return data
      })

    let old = await service.refreshIfNeeded(appVersion: "0.98.3")
    XCTAssertEqual(old.map(\.description), ["v3.2.14"])

    // 刚升级 App：新版本那份还是空的，不能被旧版本刚拉过的时间挡住。
    let upgraded = await service.refreshIfNeeded(appVersion: "0.98.4")
    XCTAssertEqual(upgraded.map(\.description), ["v3.2.15"])
    XCTAssertEqual(counter.count, 2)

    _ = await service.refreshIfNeeded(appVersion: "0.98.4")
    XCTAssertEqual(counter.count, 2, "同一 TV 版本仍按 12 小时节流")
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
      (ManifestFixture.appSegment, ["v3.3.1", "v3.3.2"])
    ])
    let model = SystemViewModel(
      apiService: service,
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { nil }),
      manifestService: CompatibilityManifestService(defaults: defaults, fetch: { data }))

    model.backendVersion = "v3.3.1"
    // 内置登记表会随版本推进，这里只要求“拉取前等于内置最新”，不写死具体号。
    XCTAssertEqual(
      model.latestCompatibleMoviePilotVersion,
      AppVersionInfo.latestCompatibleMoviePilotVersion,
      "拉取前用内置登记表")
    XCTAssertNotNil(model.backendVersionStatusLine, "未登记前应提示可能不兼容")

    await model.checkCompatibilityManifestIfNeeded()

    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.3.2", "设置页那行跟着远端清单更新")
    XCTAssertNil(model.backendVersionStatusLine, "远端已验证的版本不再显示未验证状态")

    // 数组中以前验证过的版本也要保留，不能因为登记了新版本就退回去。
    model.backendVersion = "v3.3.2"
    XCTAssertNil(model.backendVersionStatusLine)

    // 数组以外的中间版本仍按未登记显示。
    model.backendVersion = "v3.3.3"
    XCTAssertNotNil(model.backendVersionStatusLine)

    // 只影响展示：内置登记表和功能判断都不能被远端清单改写。
    XCTAssertEqual(
      BackendCompatibilityRegistry.current.status(for: "v3.3.1"), .newerThanRegistry)
    XCTAssertNil(
      BackendVersionWarning(
        backendVersion: "v3.3.1", registry: BackendCompatibilityRegistry.current))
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
