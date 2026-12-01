import XCTest

@testable import MoviePilot_TV

final class CompatibilityManifestTests: XCTestCase {
  private let baseline = MoviePilotVersion("v3.2.14")!

  func testSegmentMatchReturnsVersionForCurrentTVSegment() {
    let data = ManifestFixture.document([("0.99", "v3.2.15")])
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "v0.99.1", baseline: baseline)?.description,
      "v3.2.15")
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: " 0.99.7 \n", baseline: baseline)?.description,
      "v3.2.15")
  }

  func testExactTVVersionWinsOverSegment() {
    let data = ManifestFixture.document([("0.99", "v3.2.15"), ("0.99.1", "v3.2.16")])
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "v0.99.1", baseline: baseline)?.description,
      "v3.2.16")
    // 精确段只覆盖自己，其他补丁号仍用版本段。
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "v0.99.2", baseline: baseline)?.description,
      "v3.2.15")
  }

  func testOtherTVSegmentsAreIgnored() {
    let data = ManifestFixture.document([("0.98", "v3.2.15"), ("1.0", "v3.2.16")])
    XCTAssertNil(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "v0.99.1", baseline: baseline))
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "v1.0.0", baseline: baseline)?.description,
      "v3.2.16")
  }

  func testWildcardAndSuffixedTVVersionsMatchNumericSegment() {
    let data = ManifestFixture.document([("v0.99.x", "v3.2.15")])
    XCTAssertNotNil(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "0.99.3", baseline: baseline))
    XCTAssertNotNil(
      CompatibilityManifest.latestMoviePilotVersion(
        from: data, appVersion: "0.99.3-beta", baseline: baseline))
    XCTAssertNil(CompatibilityManifest.matchRank("0.99.x.y", appVersion: "0.99.3"))
    XCTAssertNil(CompatibilityManifest.matchRank("abc", appVersion: "0.99.3"))
  }

  func testVersionMustIncreaseBeyondBuiltInRegistry() {
    for remote in ["v3.2.14", "v3.2.13", "v3.0.4"] {
      XCTAssertNil(
        CompatibilityManifest.latestMoviePilotVersion(
          from: ManifestFixture.document([("0.99", remote)]),
          appVersion: "v0.99.1",
          baseline: baseline),
        "\(remote) 不高于内置最新版本，不应生效")
    }
    XCTAssertEqual(
      CompatibilityManifest.latestMoviePilotVersion(
        from: ManifestFixture.document([("0.99", "v3.2.15-1")]),
        appVersion: "v0.99.1",
        baseline: baseline)?.description,
      "v3.2.15-1",
      "热修复后缀是官方稳定版本，允许登记")
  }

  func testMalformedDocumentsAreIgnored() {
    let cases: [Data] = [
      Data("not json".utf8),
      Data(#"{"segments":[]}"#.utf8),
      ManifestFixture.document([("0.99", "v3.2.15")], schema: 2),
      ManifestFixture.document([("0.99", "v3.2")]),
      ManifestFixture.document([("0.99", "latest")]),
      ManifestFixture.document([("abc", "v3.2.15")]),
      ManifestFixture.document([("0.99.x.y", "v3.2.15")]),
      ManifestFixture.document([]),
    ]
    for data in cases {
      XCTAssertNil(
        CompatibilityManifest.latestMoviePilotVersion(
          from: data, appVersion: "v0.99.1", baseline: baseline))
    }
  }

  func testDisplayRegistryOnlyAddsNewerVersion() {
    let current = BackendCompatibilityRegistry.current
    let merged = CompatibilityManifest.displayRegistry(
      adding: MoviePilotVersion("v3.2.15"), to: current)

    XCTAssertEqual(merged.latestVersion.description, "v3.2.15")
    XCTAssertEqual(merged.minimumVersion, current.minimumVersion)
    XCTAssertEqual(merged.status(for: "v3.2.15"), .registered)
    XCTAssertEqual(current.status(for: "v3.2.15"), .newerThanRegistry, "内置登记表不能被改动")

    XCTAssertEqual(
      CompatibilityManifest.displayRegistry(adding: MoviePilotVersion("v3.2.14"), to: current),
      current, "同版本或更低版本不生效")
    XCTAssertEqual(
      CompatibilityManifest.displayRegistry(adding: nil, to: current), current)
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
      (ManifestFixture.appSegment, "v3.2.15")
    ])
    let service = CompatibilityManifestService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return data
      })

    XCTAssertNil(service.cachedLatest(appVersion: ManifestFixture.appVersion))

    let first = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(first?.description, "v3.2.15")
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(
      service.cachedLatest(appVersion: ManifestFixture.appVersion)?.description, "v3.2.15")

    let throttled = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(throttled?.description, "v3.2.15")
    XCTAssertEqual(counter.count, 1, "节流期内不得重复请求")

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    _ = await service.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(counter.count, 2, "超过间隔后重新请求")
  }

  func testRefreshKeepsCacheWhenFetchFails() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let data = ManifestFixture.document([(ManifestFixture.appSegment, "v3.2.15")])
    let success = CompatibilityManifestService(
      defaults: defaults, now: { clock }, fetch: { data })
    _ = await success.refreshIfNeeded(appVersion: ManifestFixture.appVersion)

    let counter = ManifestCallCounter()
    let failing = CompatibilityManifestService(
      defaults: defaults,
      now: { clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 60) },
      fetch: {
        _ = counter.increment()
        return nil
      })
    let result = await failing.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(result?.description, "v3.2.15", "失败时保留上次的结果")
    XCTAssertEqual(
      failing.cachedLatest(appVersion: ManifestFixture.appVersion)?.description, "v3.2.15")
    XCTAssertEqual(counter.count, 1)

    _ = await failing.refreshIfNeeded(appVersion: ManifestFixture.appVersion)
    XCTAssertEqual(counter.count, 1, "失败也记检查时间，避免反复请求")
  }

  func testBadOrLowerManifestDoesNotReplaceCache() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let appVersion = ManifestFixture.appVersion
    let good = ManifestFixture.document([(ManifestFixture.appSegment, "v3.2.17")])
    let first = CompatibilityManifestService(defaults: defaults, now: { clock }, fetch: { good })
    let firstValue = await first.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(firstValue?.description, "v3.2.17")

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let broken = CompatibilityManifestService(
      defaults: defaults, now: { clock }, fetch: { Data("not json".utf8) })
    let brokenValue = await broken.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(brokenValue?.description, "v3.2.17", "坏数据不能覆盖已经生效的缓存")

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let lower = CompatibilityManifestService(
      defaults: defaults,
      now: { clock },
      fetch: { ManifestFixture.document([(ManifestFixture.appSegment, "v3.2.16")]) })
    let lowerValue = await lower.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(lowerValue?.description, "v3.2.17", "合法但更低的清单不能覆盖已验证的版本")

    clock = clock.addingTimeInterval(CompatibilityManifestService.checkInterval + 1)
    let higher = CompatibilityManifestService(
      defaults: defaults,
      now: { clock },
      fetch: { ManifestFixture.document([(ManifestFixture.appSegment, "v3.2.18")]) })
    let higherValue = await higher.refreshIfNeeded(appVersion: appVersion)
    XCTAssertEqual(higherValue?.description, "v3.2.18", "更高的清单才替换缓存")
  }

  func testThrottleRechecksWhenClockRolledBack() async throws {
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let data = ManifestFixture.document([(ManifestFixture.appSegment, "v3.2.15")])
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

  func testRemoteVersionOnlyRegistersTheExactVersion() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let data = ManifestFixture.document([
      (ManifestFixture.appSegment, "v3.2.16")
    ])
    let model = SystemViewModel(
      apiService: service,
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { nil }),
      manifestService: CompatibilityManifestService(defaults: defaults, fetch: { data }))
    await model.checkCompatibilityManifestIfNeeded()

    model.backendVersion = "v3.2.16"
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.2.16")
    XCTAssertNil(model.backendVersionStatusLine, "远端登记的那一个版本不再提示未验证")

    // 远端只登记精确版本：内置登记表没有的中间版本仍按未登记显示。
    model.backendVersion = "v3.2.15"
    XCTAssertNotNil(model.backendVersionStatusLine)
  }

  func testSystemViewModelUsesRemoteVersionForRowAndStatus() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "CompatibilityManifestTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let data = ManifestFixture.document([
      (ManifestFixture.appSegment, "v3.2.15")
    ])
    let model = SystemViewModel(
      apiService: service,
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { nil }),
      manifestService: CompatibilityManifestService(
        defaults: defaults, fetch: { data }))

    model.backendVersion = "v3.2.15"
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.2.14", "拉取前用内置登记表")
    XCTAssertNotNil(model.backendVersionStatusLine, "未登记前应提示可能不兼容")

    await model.checkCompatibilityManifestIfNeeded()

    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "v3.2.15", "设置页那行跟着远端清单更新")
    XCTAssertNil(model.backendVersionStatusLine, "远端已验证的版本不再显示未验证状态")

    // 只影响展示：内置登记表和功能判断都不能被远端清单改写。
    XCTAssertEqual(
      BackendCompatibilityRegistry.current.status(for: "v3.2.15"), .newerThanRegistry)
    XCTAssertNil(
      BackendVersionWarning(
        backendVersion: "v3.2.15", registry: BackendCompatibilityRegistry.current))
  }
}

private enum ManifestFixture {
  static var appVersion: String { AppVersionInfo.currentAppVersion() }

  static var appSegment: String {
    let components = CompatibilityManifest.numericComponents(appVersion) ?? [0, 0]
    return components.prefix(2).map { String($0) }.joined(separator: ".")
  }

  static func document(_ segments: [(String, String)], schema: Int = 1) -> Data {
    let entries = segments
      .map { #"{"tvVersion":"\#($0.0)","latestCompatibleMoviePilotVersion":"\#($0.1)"}"# }
      .joined(separator: ",")
    return Data(#"{"schemaVersion":\#(schema),"segments":[\#(entries)]}"#.utf8)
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
