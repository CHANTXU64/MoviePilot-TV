import XCTest

@testable import MoviePilot_TV

@MainActor
final class AppUpdateTests: XCTestCase {
  private func makeService(
    defaults: UserDefaults, now: @escaping () -> Date = { Date() },
    fetch: @escaping @Sendable () async -> AppUpdateCheckResult
  ) -> AppUpdateService {
    AppUpdateService(defaults: defaults, now: now, fetchManifest: {
      .document(Data(#"{"segments":[]}"#.utf8))
    }, fetchRelease: fetch)
  }

  func testUpdateVersionOnlyReportsNewerReleases() {
    XCTAssertEqual(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0.1", currentVersion: "v0.99.1"), "v1.0.1")
    XCTAssertNil(AppUpdatePolicy.updateVersion(latestTag: "v0.99.1", currentVersion: "v0.99.1"))
    XCTAssertNil(AppUpdatePolicy.updateVersion(latestTag: "v0.99.0", currentVersion: "v0.99.1"))
    XCTAssertEqual(
      AppUpdatePolicy.updateVersion(latestTag: " v1.0.1 ", currentVersion: "v0.99.1"), "v1.0.1")
    XCTAssertNil(AppUpdatePolicy.updateVersion(latestTag: "", currentVersion: "v0.99.1"))
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "latest", currentVersion: "v0.99.1"),
      "比较不了的标签不提示")
    XCTAssertNil(AppUpdatePolicy.updateVersion(latestTag: nil, currentVersion: "v0.99.1"))
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0.1", currentVersion: "未知"),
      "读不出当前版本时不提示")

    // 只接受纯三段版本：带后缀、段数不对的标签一律忽略。
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0", currentVersion: "v0.99.1"),
      "两段标签不是纯三段版本")
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0.0-beta", currentVersion: "v0.99.1"),
      "带后缀的标签不能当成正式版提示")
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0.0.1", currentVersion: "v0.99.1"))
    XCTAssertNil(
      AppUpdatePolicy.updateVersion(latestTag: "v1.0.0-1", currentVersion: "v0.99.1"))
    XCTAssertEqual(
      AppUpdatePolicy.updateVersion(latestTag: "1.0.1", currentVersion: "v0.99.1"), "v1.0.1",
      "缺 v 时统一补上")
  }

  func testReleaseTagFilterAcceptsOnlyThreeComponentVersions() {
    XCTAssertEqual(AppUpdatePolicy.releaseVersion("v1.2.3"), "v1.2.3")
    XCTAssertEqual(AppUpdatePolicy.releaseVersion(" 1.2.3 "), "v1.2.3")
    let rejected: [String?] = [
      nil, "", "v1.2", "v1.2.3.4", "v1.2.3-beta", "v1.2.3-rc.1", "v1.2.3+build",
      "v1.2.3-1", "latest", "v01.2.3", "v 1.2.3",
    ]
    for tag in rejected {
      XCTAssertNil(AppUpdatePolicy.releaseVersion(tag), "\(tag ?? "nil") 不应被接受")
    }
  }

  func testReleaseJSONDistinguishesUnavailableFromFailure() {
    let ready = Data(#"{"tag_name":"v1.0.1","assets":[{"name":"MoviePilot-TV.ipa","state":"uploaded"}]}"#.utf8)
    let pending = Data(#"{"tag_name":"v1.0.1","assets":[]}"#.utf8)
    let otherAsset = Data(#"{"tag_name":"v1.0.1","assets":[{"name":"notes.txt","state":"uploaded"}]}"#.utf8)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: ready, statusCode: 200), .installable("v1.0.1"))
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: pending, statusCode: 200), .waitingForIPA)
    let interrupted = Data(#"{"tag_name":"v1.0.1","assets":[{"name":"MoviePilot-TV.ipa","state":"starter"}]}"#.utf8)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: interrupted, statusCode: 200), .waitingForIPA)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: otherAsset, statusCode: 200), .waitingForIPA)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: Data(), statusCode: 404), .noRelease)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: ready, statusCode: 429), .failed)
    XCTAssertEqual(AppUpdatePolicy.checkResult(from: ready, statusCode: 500), .failed)

    for invalid in [
      "not json",
      #"{"tag_name":"v1.0.0-beta","assets":[{"name":"MoviePilot-TV.ipa","state":"uploaded"}]}"#,
      #"{"tag_name":"v1.0.1"}"#,
      #"{"tag_name":"v1.0.1","assets":[{}]}"#,
    ] {
      XCTAssertEqual(AppUpdatePolicy.checkResult(from: Data(invalid.utf8), statusCode: 200), .failed)
    }
  }

  func testRefreshCachesLatestTagAndThrottlesRequests() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = CallCounter()
    let service = makeService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return .installable("v1.0.1")
      })

    let first = await service.refreshIfNeeded(appVersion: "v1.0.0").latestTag
    XCTAssertEqual(first, "v1.0.1")
    XCTAssertEqual(service.cachedSnapshot(appVersion: "v1.0.0").latestTag, "v1.0.1", "缓存里存最新版本号")
    XCTAssertEqual(counter.count, 1)

    let throttled = await service.refreshIfNeeded(appVersion: "v1.0.0").latestTag
    XCTAssertEqual(throttled, "v1.0.1", "节流期内仍返回缓存")
    XCTAssertEqual(counter.count, 1, "节流期内不得重复请求")

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval + 1)
    _ = await service.refreshIfNeeded(appVersion: "v1.0.0")
    XCTAssertEqual(counter.count, 2, "超过间隔后重新请求")
  }

  func testRefreshKeepsCachedTagWhenRequestFails() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let success = makeService(
      defaults: defaults, now: { clock }, fetch: { .installable("v1.0.1") })
    _ = await success.refreshIfNeeded(appVersion: "v1.0.0")
    XCTAssertEqual(success.cachedSnapshot(appVersion: "v1.0.0").latestTag, "v1.0.1")

    let counter = CallCounter()
    var failingClock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval + 60)
    let failing = AppUpdateService(defaults: defaults, now: { failingClock }, fetchManifest: {
      .document(Data("""
        {"segments":[{"tvVersion":"1.0.0","compatibleMoviePilotVersions":[],"incompatibleMoviePilotFrom":"v3.5.2"}]}
        """.utf8))
    }, fetchRelease: {
      _ = counter.increment()
      return .failed
    })
    let backend = try XCTUnwrap(MoviePilotVersion("v3.5.2"))
    let checks = AppVersionChecks(appVersion: "v1.0.0", service: failing)
    await checks.refreshIfNeeded()
    XCTAssertEqual(failing.cachedSnapshot(appVersion: "v1.0.0").latestTag, "v1.0.1")
    XCTAssertTrue(checks.compatibility.isIncompatible(backend))
    XCTAssertEqual(checks.availableUpdate(for: backend), "v1.0.1")
    XCTAssertNil(checks.confirmedUpdate(for: backend), "上次发布检查失败，不能按旧缓存弹全局更新提示")
    XCTAssertEqual(counter.count, 1)

    failingClock = failingClock.addingTimeInterval(60 * 60 - 1)
    _ = await failing.refreshIfNeeded(appVersion: "v1.0.0")
    XCTAssertEqual(counter.count, 1, "失败后至少等一小时才重查")
    failingClock = failingClock.addingTimeInterval(1)
    _ = await failing.refreshIfNeeded(appVersion: "v1.0.0")
    XCTAssertEqual(counter.count, 2)
  }

  func testWaitingForIPAUsesShortRetryAndRemovedIPAClearsDisplayedUpdate() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let unready = Data(#"{"tag_name":"v999.0.0","assets":[]}"#.utf8)
    let ready = Data(#"{"tag_name":"v999.0.0","assets":[{"name":"MoviePilot-TV.ipa","state":"uploaded"}]}"#.utf8)
    let responses = ReleaseResponses([unready, ready, unready, ready])
    let updates = makeService(defaults: defaults, now: { clock }) {
      guard let data = await responses.next() else { return .failed }
      return AppUpdatePolicy.checkResult(from: data, statusCode: 200)
    }
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance(), appUpdateService: updates)

    await model.checkVersionsIfNeeded()
    XCTAssertNil(model.availableAppUpdateVersion)
    clock = clock.addingTimeInterval(60 * 60 - 1)
    await model.checkVersionsIfNeeded()
    XCTAssertNil(model.availableAppUpdateVersion)

    clock = clock.addingTimeInterval(1)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(model.availableAppUpdateVersion, "v999.0.0")

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    await model.checkVersionsIfNeeded()
    XCTAssertNil(model.availableAppUpdateVersion, "IPA 被移除后，设置页立即撤下更新提示")
    XCTAssertNil(updates.cachedSnapshot(appVersion: model.appVersion).latestTag)

    clock = clock.addingTimeInterval(VersionCheckSchedule.retryInterval)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(model.availableAppUpdateVersion, "v999.0.0")
  }

  func testMissingReleaseClearsUpdateAndWaitsRegularIntervalBeforeCheckingAgain() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = CallCounter()
    let updates = makeService(defaults: defaults, now: { clock }) {
      if counter.increment() == 2 {
        return AppUpdatePolicy.checkResult(from: Data(), statusCode: 404)
      }
      return .installable("v999.0.0")
    }
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance(), appUpdateService: updates)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(model.availableAppUpdateVersion, "v999.0.0")

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval)
    await model.checkVersionsIfNeeded()
    XCTAssertNil(model.availableAppUpdateVersion)
    XCTAssertNil(updates.cachedSnapshot(appVersion: model.appVersion).latestTag)

    clock = clock.addingTimeInterval(VersionCheckSchedule.regularInterval - 1)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(counter.count, 2)
    XCTAssertNil(model.availableAppUpdateVersion)

    clock = clock.addingTimeInterval(1)
    await model.checkVersionsIfNeeded()
    XCTAssertEqual(counter.count, 3)
    XCTAssertEqual(model.availableAppUpdateVersion, "v999.0.0")
  }

  func testInFlightCheckIsSharedByRebuiltSettingsPage() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let gate = FetchGate()
    let counter = CallCounter()
    let first = makeService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        await gate.wait()
        return .installable("v1.0.1")
      })
    let inFlight = Task { await first.refreshIfNeeded(appVersion: "v1.0.0").latestTag }

    var waited = 0
    while counter.count == 0, waited < 200 {
      try await Task.sleep(for: .milliseconds(5))
      waited += 1
    }
    XCTAssertEqual(counter.count, 1, "第一次请求应已进入网络阶段")

    // 请求在途时设置页被重建：新实例复用同一请求，不再发第二次。
    let rebuiltCounter = CallCounter()
    let rebuilt = makeService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = rebuiltCounter.increment()
        return .installable("v1.0.1")
      })
    let rebuiltTask = Task { await rebuilt.refreshIfNeeded(appVersion: "v1.0.0").latestTag }
    try await Task.sleep(for: .milliseconds(50))

    await gate.open()
    let value = await rebuiltTask.value
    _ = await inFlight.value

    XCTAssertEqual(value, "v1.0.1")
    XCTAssertEqual(counter.count, 1)
    XCTAssertEqual(rebuiltCounter.count, 0, "重建的设置页应等待同一在途请求")
  }

  func testSettingsRefreshUpdatesBackendVersionStatus() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = SystemViewModel(
      apiService: service,
      appUpdateService: makeService(defaults: defaults, fetch: { .failed }))

    let newer = unregisteredVersionAboveCurrentRegistry()
    model.backendVersion = BackendCompatibilityRegistry.current.latestVersion.description
    XCTAssertTrue(model.versionStatusLines.isEmpty)

    // 留在设置页时切后台升级 MoviePilot，回来时全局设置刷新，状态行必须跟着变。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: newer)
    XCTAssertEqual(model.backendVersion, newer)
    XCTAssertEqual(
      model.versionStatusLines, [.init(text: "当前连接的是较新的 MoviePilot \(newer)，可能有兼容性问题")])

    // 成功读到设置但版本字段缺失：清空状态，不能继续显示旧的“较新版本”。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: nil)
    XCTAssertNil(model.backendVersion)
    XCTAssertTrue(model.versionStatusLines.isEmpty)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: newer)
    XCTAssertNotNil(model.backendVersionStatusLine)
    service.settingsForTesting = nil
    XCTAssertNil(model.backendVersion)
    XCTAssertTrue(model.versionStatusLines.isEmpty)
  }

  func testVersionStatusLinesCombineBackendStateAndAppUpdate() async throws {
    let service = APIService.isolatedTestingInstance()
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let model = SystemViewModel(
      apiService: service,
      appUpdateService: makeService(defaults: defaults, fetch: { .installable("v999.0.0") }))

    let newer = unregisteredVersionAboveCurrentRegistry()
    model.backendVersion = BackendCompatibilityRegistry.current.latestVersion.description
    XCTAssertTrue(model.versionStatusLines.isEmpty, "已登记且无更新时不显示状态区")

    model.backendVersion = newer
    XCTAssertEqual(model.versionStatusLines, [.init(text: "当前连接的是较新的 MoviePilot \(newer)，可能有兼容性问题")])

    await model.checkVersionsIfNeeded()
    XCTAssertEqual(
      model.versionStatusLines,
      [
        .init(text: "当前连接的是较新的 MoviePilot \(newer)，可能有兼容性问题"),
        .init(text: "有新版本 v999.0.0，请在原安装渠道查看更新"),
      ]
    )

    model.backendVersion = nil
    XCTAssertEqual(model.versionStatusLines, [.init(text: "有新版本 v999.0.0，请在原安装渠道查看更新")])

    model.backendVersion = "v2.15.5"
    XCTAssertEqual(
      model.versionStatusLines.first,
      SystemViewModel.StatusLine(text: "当前连接的 MoviePilot v2.15.5 版本过低，可能有兼容性问题，建议升级"))
  }
  private func unregisteredVersionAboveCurrentRegistry() -> String {
    let latest = BackendCompatibilityRegistry.current.latestVersion
    return "v\(latest.major).\(latest.minor).\(latest.patch + 1)"
  }
}

private actor ReleaseResponses {
  private var values: [Data]

  init(_ values: [Data]) { self.values = values }

  func next() -> Data? {
    values.isEmpty ? nil : values.removeFirst()
  }
}

/// 让第一次请求停在网络阶段，用来观察“在途期间重建页面”的行为。
private actor FetchGate {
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

/// 统计检查次数；`@Sendable` 的取数闭包不能捕获可变局部变量。
private final class CallCounter: @unchecked Sendable {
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
