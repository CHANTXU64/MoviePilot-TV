import XCTest

@testable import MoviePilot_TV

@MainActor
final class AppUpdateTests: XCTestCase {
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

  func testReleaseJSONParsingIgnoresFailedResponses() throws {
    let ok = Data(
      #"{"tag_name":"v1.0.1","published_at":"2026-11-30T00:00:00Z","assets":[{"name":"MoviePilot-TV-unsigned.ipa"}]}"#
        .utf8)
    XCTAssertEqual(AppUpdatePolicy.latestTag(fromReleaseData: ok), "v1.0.1")

    XCTAssertNil(
      AppUpdatePolicy.latestTag(fromReleaseData: ok, statusCode: 500), "非 2xx 不解析")
    XCTAssertNil(AppUpdatePolicy.latestTag(fromReleaseData: Data("not json".utf8)))
    XCTAssertNil(
      AppUpdatePolicy.latestTag(
        fromReleaseData: Data(
          #"{"tag_name":"v1.0.0-beta","assets":[{"name":"MoviePilot-TV-unsigned.ipa"}]}"#.utf8)),
      "带后缀的标签不缓存")

    // Release 先创建、IPA 后上传：没有安装包时不能提示下载。
    let noAssets = Data(#"{"tag_name":"v1.0.1"}"#.utf8)
    XCTAssertNil(AppUpdatePolicy.latestTag(fromReleaseData: noAssets), "资产还没上传")
    let otherAsset = Data(
      #"{"tag_name":"v1.0.1","assets":[{"name":"notes.txt"}]}"#.utf8)
    XCTAssertNil(AppUpdatePolicy.latestTag(fromReleaseData: otherAsset), "没有 IPA 资产")
    let emptyAssets = Data(#"{"tag_name":"v1.0.1","assets":[]}"#.utf8)
    XCTAssertNil(AppUpdatePolicy.latestTag(fromReleaseData: emptyAssets))
    XCTAssertNil(
      AppUpdatePolicy.latestTag(fromReleaseData: Data(#"{"message":"rate limited"}"#.utf8)))
  }

  func testThrottleSkipsRepeatedChecks() {
    XCTAssertEqual(AppUpdatePolicy.checkInterval, 12 * 60 * 60, "两次检查间隔为 12 小时")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertTrue(AppUpdatePolicy.shouldCheck(lastCheckedAt: nil, now: now))
    XCTAssertFalse(
      AppUpdatePolicy.shouldCheck(lastCheckedAt: now.addingTimeInterval(-3600), now: now))
    XCTAssertTrue(
      AppUpdatePolicy.shouldCheck(
        lastCheckedAt: now.addingTimeInterval(-AppUpdatePolicy.checkInterval - 1), now: now))
    XCTAssertTrue(
      AppUpdatePolicy.shouldCheck(lastCheckedAt: now.addingTimeInterval(3600), now: now),
      "上次检查时间晚于现在（时钟被往回调）时重新检查")
  }

  func testRefreshCachesLatestTagAndThrottlesRequests() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let counter = CallCounter()
    let service = AppUpdateService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        return "v1.0.1"
      })

    let first = await service.refreshIfNeeded()
    XCTAssertEqual(first, "v1.0.1")
    XCTAssertEqual(service.cachedLatestTag, "v1.0.1", "缓存里存最新版本号")
    XCTAssertEqual(counter.count, 1)

    let throttled = await service.refreshIfNeeded()
    XCTAssertEqual(throttled, "v1.0.1", "节流期内仍返回缓存")
    XCTAssertEqual(counter.count, 1, "节流期内不得重复请求")

    clock = clock.addingTimeInterval(AppUpdatePolicy.checkInterval + 1)
    _ = await service.refreshIfNeeded()
    XCTAssertEqual(counter.count, 2, "超过间隔后重新请求")
  }

  func testRefreshKeepsCachedTagWhenRequestFails() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let success = AppUpdateService(
      defaults: defaults, now: { clock }, fetch: { "v1.0.1" })
    _ = await success.refreshIfNeeded()
    XCTAssertEqual(success.cachedLatestTag, "v1.0.1")

    let counter = CallCounter()
    let failing = AppUpdateService(
      defaults: defaults,
      now: { clock.addingTimeInterval(AppUpdatePolicy.checkInterval + 60) },
      fetch: {
        _ = counter.increment()
        return nil
      })
    let result = await failing.refreshIfNeeded()
    XCTAssertEqual(result, "v1.0.1", "请求失败时保留上次的结果")
    XCTAssertEqual(failing.cachedLatestTag, "v1.0.1")
    XCTAssertEqual(counter.count, 1)

    // 失败也记录检查时间，避免网络不好时反复请求。
    _ = await failing.refreshIfNeeded()
    XCTAssertEqual(counter.count, 1)
  }

  func testInFlightCheckIsSharedByRebuiltSettingsPage() async throws {
    let suite = "AppUpdateTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let clock = Date(timeIntervalSince1970: 1_800_000_000)
    let gate = FetchGate()
    let counter = CallCounter()
    let first = AppUpdateService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = counter.increment()
        await gate.wait()
        return "v1.0.1"
      })
    let inFlight = Task { await first.refreshIfNeeded() }

    var waited = 0
    while counter.count == 0, waited < 200 {
      try await Task.sleep(for: .milliseconds(5))
      waited += 1
    }
    XCTAssertEqual(counter.count, 1, "第一次请求应已进入网络阶段")

    // 请求在途时设置页被重建：新实例复用同一请求，不再发第二次。
    let rebuiltCounter = CallCounter()
    let rebuilt = AppUpdateService(
      defaults: defaults,
      now: { clock },
      fetch: {
        _ = rebuiltCounter.increment()
        return "v1.0.1"
      })
    let rebuiltTask = Task { await rebuilt.refreshIfNeeded() }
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
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { nil }),
      manifestService: CompatibilityManifestService(defaults: defaults, fetch: { nil }))

    model.backendVersion = "v3.2.14"
    XCTAssertTrue(model.versionStatusLines.isEmpty)

    // 留在设置页时切后台升级 MoviePilot，回来时全局设置刷新，状态行必须跟着变。
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.15")
    XCTAssertEqual(model.backendVersion, "v3.2.15")
    XCTAssertEqual(
      model.versionStatusLines, ["当前连接的是较新的 MoviePilot v3.2.15，可能有兼容性问题"])

    // 成功读到设置但版本字段缺失：清空状态，不能继续显示旧的“较新版本”。
    service.settings = GlobalSettings(BACKEND_VERSION: nil)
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
      appUpdateService: AppUpdateService(defaults: defaults, fetch: { "v999.0.0" }),
      manifestService: CompatibilityManifestService(defaults: defaults, fetch: { nil }))

    model.backendVersion = "v3.2.14"
    XCTAssertTrue(model.versionStatusLines.isEmpty, "已登记且无更新时不显示状态区")

    model.backendVersion = "v3.2.15"
    XCTAssertEqual(model.versionStatusLines, ["当前连接的是较新的 MoviePilot v3.2.15，可能有兼容性问题"])

    await model.checkAppUpdateIfNeeded()
    XCTAssertEqual(
      model.versionStatusLines,
      [
        "当前连接的是较新的 MoviePilot v3.2.15，可能有兼容性问题",
        "有新版本 v999.0.0，可前往 GitHub 下载",
      ]
    )

    model.backendVersion = nil
    XCTAssertEqual(model.versionStatusLines, ["有新版本 v999.0.0，可前往 GitHub 下载"])

    model.backendVersion = "v2.15.5"
    XCTAssertEqual(
      model.versionStatusLines.first, "当前连接的 MoviePilot v2.15.5 版本过低，可能有兼容性问题，建议升级")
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
