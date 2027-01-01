import XCTest

@testable import MoviePilot_TV

private enum CoalescingCacheTestError: Error, Equatable {
  case stale
  case latest
  case rejected
}

@MainActor
private final class LoadGate {
  private var isOpen = false
  private var arrivals = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    arrivals += 1
    let pendingArrivalWaiters = arrivalWaiters
    arrivalWaiters.removeAll()
    pendingArrivalWaiters.forEach { $0.resume() }
    guard !isOpen else { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func waitForArrival() async {
    guard arrivals == 0 else { return }
    await withCheckedContinuation { continuation in
      arrivalWaiters.append(continuation)
    }
  }

  func open() {
    isOpen = true
    let pendingWaiters = waiters
    waiters.removeAll()
    pendingWaiters.forEach { $0.resume() }
  }
}

@MainActor
private final class LoadProbe {
  var loadCount = 0
  var joinedWaiterStarted = false
  var rejectsCaller = false
  var cancelledCallerReturned = false
}

@MainActor
private final class RefreshHolder {
  var task: Task<String, Error>?
}

private final class TestClock {
  var date = Date(timeIntervalSince1970: 1_000)
}

@MainActor
final class CoalescingCacheTests: XCTestCase {
  private func countingLoad(
    _ value: String,
    probe: LoadProbe
  ) -> @MainActor () async throws -> String {
    {
      probe.loadCount += 1
      return value
    }
  }

  func testPreviewOnlyKeepsDisplayFieldsButJoinsLiveReads() async throws {
    let cache = CoalescingCache<String, [Int]>(ttl: 600, capacity: 2, previewOnly: { Array($0.prefix(1)) })
    let initial = try await cache.value(for: "season", validate: {}) { [1, 20] }
    XCTAssertEqual(initial, [1, 20])
    XCTAssertEqual(cache.cachedValue(for: "season"), [1])
    let gate = LoadGate()
    let first = Task {
      try await cache.value(for: "season", validate: {}) {
        await gate.wait()
        return [2, 50]
      }
    }
    for _ in 0..<100 where cache.waitingCallers(for: "season") == 0 { await Task.yield() }
    let second = Task {
      try await cache.value(for: "season", validate: {}) {
        XCTFail("同一季的并发读取应共用本轮结果")
        return []
      }
    }
    for _ in 0..<100 where cache.waitingCallers(for: "season") < 2 { await Task.yield() }
    XCTAssertEqual(cache.waitingCallers(for: "season"), 2)
    gate.open()
    let values = try await [first.value, second.value]
    XCTAssertEqual(values, [[2, 50], [2, 50]])
    XCTAssertEqual(cache.cachedValue(for: "season"), [2])
  }

  func testRefreshFallbackKeepsDisplayValueUntilVerifiedAgain() async throws {
    let cache = CoalescingCache<String, String>(
      ttl: 60, capacity: 2, ttlForValue: { $0.isEmpty ? nil : 60 })
    _ = try await cache.value(for: "season", validate: {}) { "old" }
    XCTAssertFalse(cache.isRefreshFallback(for: "season"))
    let gate = LoadGate()
    let refresh = Task {
      try await cache.value(for: "season", forceRefresh: true, validate: {}) {
        await gate.wait()
        throw URLError(.timedOut)
      }
    }
    await gate.waitForArrival()
    XCTAssertTrue(cache.isRefreshFallback(for: "season"))
    XCTAssertEqual(cache.cachedValue(for: "season"), "old")
    gate.open()
    if case .success = await refresh.result { XCTFail("应返回本次刷新错误") }
    XCTAssertTrue(cache.isRefreshFallback(for: "season"))
    _ = try await cache.value(for: "season", forceRefresh: true, validate: {}) { "" }
    XCTAssertTrue(cache.isRefreshFallback(for: "season"))
    XCTAssertEqual(cache.cachedValue(for: "season"), "old")
    _ = try await cache.value(for: "season", forceRefresh: true, validate: {}) { "new" }
    XCTAssertFalse(cache.isRefreshFallback(for: "season"))
    XCTAssertEqual(cache.cachedValue(for: "season"), "new")
  }

  func testIndependentFlightsShareCompletedResultsAndIgnoreOlderCompletions() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let slow = Task {
      try await cache.value(for: "item", flightGroup: UUID(), validate: {}) {
        await gate.wait()
        return "panel"
      }
    }
    await gate.waitForArrival()
    XCTAssertNil(cache.pendingLoad(for: "item"))
    let normal = try await cache.value(for: "item", validate: {}) { "header" }
    gate.open()
    let late = try await slow.value
    XCTAssertEqual(normal, "header")
    XCTAssertEqual(late, "panel")
    let next = try await cache.value(for: "item", flightGroup: UUID(), validate: {}) { "unexpected" }
    XCTAssertEqual(next, "header")
  }

  func testFailedShortReadDoesNotPreventPanelFromCachingItsResult() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let slow = Task {
      try await cache.value(for: "item", flightGroup: UUID(), validate: {}) {
        await gate.wait()
        return "panel"
      }
    }
    await gate.waitForArrival()
    let failed = try? await cache.value(for: "item", validate: {}) { throw CoalescingCacheTestError.rejected }
    XCTAssertNil(failed)
    gate.open()
    _ = try await slow.value
    XCTAssertEqual(cache.cachedValue(for: "item"), "panel")
  }

  func testGroupedReadSharesItsBudgetAndCancelsWhenAbandoned() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let group = UUID()
    let gate = LoadGate()
    let started = LoadGate()
    let cancelled = LoadGate()
    let first = Task {
      try await cache.value(for: "item", flightGroup: group, validate: {}) {
        started.open()
        do {
          try await Task.sleep(for: .seconds(5))
        } catch {
          cancelled.open()
          throw error
        }
        return "unexpected"
      }
    }
    await started.wait()
    let other = Task {
      try await cache.value(for: "item", flightGroup: group, validate: { gate.open() }) {
        XCTFail("同一轮应复用在途读取")
        return "unexpected"
      }
    }
    await gate.wait()
    first.cancel()
    _ = try? await first.value
    other.cancel()
    _ = try? await other.value
    let stopped: Bool? = await PlaybackMetadataLookup.withinTimeout(.seconds(1)) {
      await cancelled.wait()
      return true
    }
    cancelled.open()
    XCTAssertEqual(stopped, true)
    XCTAssertNil(cache.cachedValue(for: "item"))
  }

  func testQueueChecksCoverageWhenJoiningAnOrdinaryCardRead() async throws {
    let cache = CoalescingCache<String, Set<Int>>(ttl: 60, capacity: 2)
    let gate = LoadGate()
    let cards = Task {
      try await cache.value(for: "series", validate: {}) {
        await gate.wait()
        return Set(1...20)
      }
    }
    await gate.waitForArrival()
    var reads = 0
    let queue = try await cache.value(
      for: "series", acceptsCachedValue: { $0.contains(21) }, checkJoinedValue: true,
      validate: { gate.open() }
    ) {
      reads += 1
      return Set(1...21)
    }
    let first = try await cards.value
    // 卡片若在补查开始后恢复执行，会沿取代链拿到同一份完整清单。
    XCTAssertTrue(first == Set(1...20) || first == Set(1...21))
    XCTAssertEqual(queue, Set(1...21))
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(cache.cachedValue(for: "series"), queue)
  }

  func testLightweightRequestOnlyRetainsResponseWhenJoinedByDetail() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 2)
    let gate = LoadGate()
    let first = Task {
      try await cache.value(for: "key", retainResult: false, validate: {}) {
        await gate.wait()
        return "shared"
      }
    }
    await gate.waitForArrival()
    let joined = Task {
      try await cache.value(for: "key", validate: {}, load: { "duplicate" })
    }
    await Task.yield()
    gate.open()
    let result = try await joined.value
    _ = try await first.value
    XCTAssertEqual(result, "shared")
    XCTAssertEqual(cache.cachedValue(for: "key"), "shared")
    _ = try await cache.value(for: "light", retainResult: false, validate: {}, load: { "one-off" })
    XCTAssertNil(cache.cachedValue(for: "light"))
  }

  func testConcurrentReadsShareOneInFlightLoad() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    let first = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await gate.wait()
        return "shared"
      }
    }
    await gate.waitForArrival()

    let second = Task {
      probe.joinedWaiterStarted = true
      return try await cache.value(
        for: "key",
        validate: {},
        load: countingLoad("unexpected", probe: probe)
      )
    }
    await Task.yield()
    XCTAssertTrue(probe.joinedWaiterStarted)
    gate.open()

    let firstValue = try await first.value
    let secondValue = try await second.value
    XCTAssertEqual(firstValue, "shared")
    XCTAssertEqual(secondValue, "shared")
    XCTAssertEqual(probe.loadCount, 1)
  }

  /// 可以在加载完成后再等已取到的加载，不发起第二次请求。
  func testPendingLoadCanBeAwaitedAfterCompletion() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()
    let read = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await gate.wait()
        return "value"
      }
    }
    await gate.waitForArrival()
    let wait = try XCTUnwrap(cache.pendingLoad(for: "key"))
    XCTAssertNil(cache.pendingLoad(for: "other"))
    gate.open()
    _ = try await read.value
    try await wait()
    XCTAssertNil(cache.pendingLoad(for: "key"), "加载完成后不再算在途")
    XCTAssertEqual(cache.cachedValue(for: "key"), "value", "只读查询不影响缓存")
  }

  /// 加载失败同样算完成：不再是在途，也没有可读的值。
  func testPendingLoadPreservesFailureWithoutRestarting() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let read = Task {
      try await cache.value(for: "key", validate: {}) {
        await gate.wait()
        throw CoalescingCacheTestError.latest
      }
    }
    await gate.waitForArrival()
    let wait = try XCTUnwrap(cache.pendingLoad(for: "key"))
    gate.open()
    do {
      _ = try await read.value
      XCTFail("加载应该失败")
    } catch {}
    do {
      try await wait()
      XCTFail("稍后再等也应收到这次加载的失败")
    } catch {
      XCTAssertEqual(error as? CoalescingCacheTestError, .latest)
    }
    XCTAssertNil(cache.pendingLoad(for: "key"))
    XCTAssertNil(cache.cachedValue(for: "key"))
  }

  func testPendingLoadDoesNotFollowANewGeneration() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let first = Task {
      try await cache.value(for: "key", validate: { try Task.checkCancellation() }) {
        await gate.wait()
        return "old"
      }
    }
    await gate.waitForArrival()
    let wait = try XCTUnwrap(cache.pendingLoad(for: "key"))
    first.cancel()
    _ = await first.result
    cache.invalidateAll()
    _ = try await cache.value(for: "key", validate: {}) { "new" }
    gate.open()
    do {
      try await wait()
      XCTFail("旧加载不能把新一轮的结果当作自己的")
    } catch is CancellationError {}
    XCTAssertEqual(cache.cachedValue(for: "key"), "new")
  }

  /// 一直等到被取消的加载：取消时记下来并抛出取消。
  private func loadUntilCancelled(_ probe: LoadProbe, value: String = "late") -> @MainActor () async throws -> String {
    {
      probe.loadCount += 1
      do {
        try await Task.sleep(for: .seconds(30))
      } catch {
        probe.cancelledCallerReturned = true
        throw error
      }
      return value
    }
  }

  func testAbandonedLoadIsCancelledWhenTheLastCallerLeaves() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10, cancelsAbandonedLoads: true)
    let probe = LoadProbe()
    let caller = Task { try await cache.value(for: "key", validate: {}, load: loadUntilCancelled(probe)) }
    for _ in 0..<100 where probe.loadCount == 0 { await Task.yield() }
    caller.cancel()
    _ = try? await caller.value
    for _ in 0..<200 where !probe.cancelledCallerReturned { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(probe.cancelledCallerReturned, "没人等了，加载被取消")
    // 之后再来的读取不跟被放弃的那次，重新加载。
    let fresh = try await cache.value(for: "key", validate: {}, load: countingLoad("fresh", probe: probe))
    XCTAssertEqual(fresh, "fresh")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testCallerArrivingAfterAbandonmentStartsANewLoad() async throws {
    // 加载不理会取消、放弃后还没结束时又来了读取：不跟被放弃的那次（它的结果没人要、可能不完整），重新加载。
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10, cancelsAbandonedLoads: true)
    let gate = LoadGate()
    let probe = LoadProbe()
    let caller = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await gate.wait()
        return "abandoned"
      }
    }
    await gate.waitForArrival()
    caller.cancel()
    _ = try? await caller.value
    // 稍后放开被放弃的那次：新的读取跟错了它时拿到它的结果（断言失败），不会一直等着。
    Task {
      try? await Task.sleep(for: .milliseconds(200))
      gate.open()
    }
    let fresh = try await cache.value(for: "key", validate: {}, load: countingLoad("fresh", probe: probe))
    XCTAssertEqual(fresh, "fresh")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testSharedLoadContinuesWhileAnotherCallerWaits() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10, cancelsAbandonedLoads: true)
    let gate = LoadGate()
    let probe = LoadProbe()
    let first = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await gate.wait()
        return "shared"
      }
    }
    await gate.waitForArrival()
    let second = Task { try await cache.value(for: "key", validate: {}, load: countingLoad("unexpected", probe: probe)) }
    await Task.yield()
    first.cancel()
    _ = try? await first.value
    gate.open()
    let value = try await second.value
    XCTAssertEqual(value, "shared")
    XCTAssertEqual(probe.loadCount, 1)
  }

  func testSupersededLoadIsCancelledWhenAbandonmentIsEnabled() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10, cancelsAbandonedLoads: true)
    let probe = LoadProbe()
    let old = Task { try await cache.value(for: "key", validate: {}, load: loadUntilCancelled(probe, value: "old")) }
    for _ in 0..<100 where probe.loadCount == 0 { await Task.yield() }
    let refreshed = try await cache.value(for: "key", forceRefresh: true, validate: {}) { "new" }
    XCTAssertEqual(refreshed, "new")
    let oldValue = try await old.value
    XCTAssertEqual(oldValue, "new", "被取代的等待者沿链拿到新的结果")
    XCTAssertTrue(probe.cancelledCallerReturned, "被取代的加载被取消")
  }

  func testFreshEntryIsReusedAndAccessRenewsExpiry() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, Int>(ttl: 10, capacity: 10, now: { clock.date })
    let probe = LoadProbe()
    let load: @MainActor () async throws -> Int = {
      probe.loadCount += 1
      return probe.loadCount
    }

    let initial = try await cache.value(for: "key", validate: {}, load: load)
    clock.date += 8
    let renewed = try await cache.value(for: "key", validate: {}, load: load)
    clock.date += 8
    let stillCached = try await cache.value(for: "key", validate: {}, load: load)
    clock.date += 11
    let reloaded = try await cache.value(for: "key", validate: {}, load: load)

    XCTAssertEqual([initial, renewed, stillCached, reloaded], [1, 1, 1, 2])
  }

  func testNonRenewingEntryExpiresFromStoreTime() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, Int>(
      ttl: 10,
      capacity: 10,
      renewsTTLOnAccess: false,
      now: { clock.date }
    )
    let probe = LoadProbe()
    let load: @MainActor () async throws -> Int = {
      probe.loadCount += 1
      return probe.loadCount
    }

    let initial = try await cache.value(for: "key", validate: {}, load: load)
    clock.date += 8
    let cached = try await cache.value(for: "key", validate: {}, load: load)
    clock.date += 3
    let reloaded = try await cache.value(for: "key", validate: {}, load: load)

    XCTAssertEqual([initial, cached, reloaded], [1, 1, 2])
  }

  func testForcedRefreshSupersedesInFlightLoadAndOlderWaiterFollowsLatest() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let staleGate = LoadGate()
    let probe = LoadProbe()

    let staleRead = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await staleGate.wait()
        return "stale"
      }
    }
    await staleGate.waitForArrival()

    let refreshed = try await cache.value(
      for: "key",
      forceRefresh: true,
      validate: {},
      load: countingLoad("latest", probe: probe)
    )
    staleGate.open()
    let staleCallerValue = try await staleRead.value
    let cachedValue = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("unexpected", probe: probe)
    )

    XCTAssertEqual(refreshed, "latest")
    XCTAssertEqual(staleCallerValue, "latest")
    XCTAssertEqual(cachedValue, "latest")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testSupersededForcedRefreshFollowsLatestInsteadOfPreRefreshCache() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let olderGate = LoadGate()
    let latestGate = LoadGate()

    _ = try await cache.value(for: "key", validate: {}) { "pre-refresh" }
    let older = Task {
      try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        await olderGate.wait()
        return "older"
      }
    }
    await olderGate.waitForArrival()
    let latest = Task {
      try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        await latestGate.wait()
        return "latest"
      }
    }
    await latestGate.waitForArrival()

    // 旧强刷先完成时，它的等待者必须继续等最新强刷，不能退回强刷前的缓存。
    olderGate.open()
    await Task.yield()
    await Task.yield()
    latestGate.open()

    let olderCallerValue = try await older.value
    let latestValue = try await latest.value
    XCTAssertEqual(olderCallerValue, "latest")
    XCTAssertEqual(latestValue, "latest")
  }

  func testSupersededWaiterReceivesLatestFailureWithoutAnotherLoad() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let olderGate = LoadGate()
    let probe = LoadProbe()

    let older = Task { () -> Result<String, CoalescingCacheTestError> in
      do {
        let value = try await cache.value(for: "key", validate: {}) {
          probe.loadCount += 1
          guard probe.loadCount == 1 else { return "unexpected-third-load" }
          await olderGate.wait()
          return "older"
        }
        return .success(value)
      } catch {
        return .failure(error as? CoalescingCacheTestError ?? .rejected)
      }
    }
    await olderGate.waitForArrival()

    do {
      _ = try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        probe.loadCount += 1
        throw CoalescingCacheTestError.latest
      }
      XCTFail("The latest forced refresh failure must reach its caller.")
    } catch {
      XCTAssertEqual(error as? CoalescingCacheTestError, .latest)
    }
    olderGate.open()

    let olderResult = await older.value
    XCTAssertEqual(olderResult, .failure(.latest))
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testWaiterOnOldestLoadFollowsEveryLaterForcedRefresh() async throws {
    let outcomes: [(middle: Result<String, CoalescingCacheTestError>,
      latest: Result<String, CoalescingCacheTestError>)] = [
        (.success("middle"), .success("latest")),
        (.failure(.stale), .success("latest")),
        (.success("middle"), .failure(.latest)),
        (.failure(.stale), .failure(.latest)),
      ]

    for outcome in outcomes {
      let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
      let oldestGate = LoadGate()
      let probe = LoadProbe()

      let oldest = Task { () -> Result<String, CoalescingCacheTestError> in
        do {
          let value = try await cache.value(for: "key", validate: {}) {
            probe.loadCount += 1
            await oldestGate.wait()
            return "oldest"
          }
          return .success(value)
        } catch {
          return .failure(error as? CoalescingCacheTestError ?? .rejected)
        }
      }
      await oldestGate.waitForArrival()

      // 中间强刷完成且其调用方已返回后，再来一次强刷；最早的调用仍要跟到最后一次。
      _ = try? await cache.value(for: "key", forceRefresh: true, validate: {}) {
        probe.loadCount += 1
        return try outcome.middle.get()
      }
      _ = try? await cache.value(for: "key", forceRefresh: true, validate: {}) {
        probe.loadCount += 1
        return try outcome.latest.get()
      }
      oldestGate.open()

      let oldestResult = await oldest.value
      XCTAssertEqual(oldestResult, outcome.latest)
      XCTAssertEqual(probe.loadCount, 3)
    }
  }

  func testForcedRefreshStartedBeforeCompletedWaiterResumesSupersedesIt() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let firstGate = LoadGate()
    let refreshGate = LoadGate()
    let holder = RefreshHolder()

    let first = Task {
      try await cache.value(for: "key", validate: {}) {
        await firstGate.wait()
        // 加载即将完成、其等待者尚未恢复时开始强刷：已完成的旧结果也必须被取代。
        holder.task = Task {
          try await cache.value(for: "key", forceRefresh: true, validate: {}) {
            await refreshGate.wait()
            return "refreshed"
          }
        }
        return "first"
      }
    }
    await firstGate.waitForArrival()
    firstGate.open()
    await refreshGate.waitForArrival()
    refreshGate.open()

    let firstCallerValue = try await first.value
    let refresh = try XCTUnwrap(holder.task)
    let refreshedValue = try await refresh.value
    XCTAssertEqual(firstCallerValue, "refreshed")
    XCTAssertEqual(refreshedValue, "refreshed")
  }

  func testSupersededFailureDoesNotReachWaitersOrReplaceLatestValue() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let staleGate = LoadGate()
    let probe = LoadProbe()

    let staleRead = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        await staleGate.wait()
        throw CoalescingCacheTestError.stale
      }
    }
    await staleGate.waitForArrival()

    let refreshed = try await cache.value(
      for: "key",
      forceRefresh: true,
      validate: {},
      load: countingLoad("latest", probe: probe)
    )
    staleGate.open()
    let staleCallerValue = try await staleRead.value

    XCTAssertEqual(refreshed, "latest")
    XCTAssertEqual(staleCallerValue, "latest")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testLatestFailureReachesAllWaitersWithoutRetryOrCaching() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    let first = Task { () -> CoalescingCacheTestError? in
      do {
        _ = try await cache.value(for: "key", validate: {}) {
          probe.loadCount += 1
          await gate.wait()
          throw CoalescingCacheTestError.latest
        }
        return nil
      } catch {
        return error as? CoalescingCacheTestError
      }
    }
    await gate.waitForArrival()

    let second = Task { () -> CoalescingCacheTestError? in
      probe.joinedWaiterStarted = true
      do {
        _ = try await cache.value(
          for: "key",
          validate: {},
          load: countingLoad("unexpected", probe: probe)
        )
        return nil
      } catch {
        return error as? CoalescingCacheTestError
      }
    }
    await Task.yield()
    XCTAssertTrue(probe.joinedWaiterStarted)
    gate.open()

    let firstError = await first.value
    let secondError = await second.value
    XCTAssertEqual(firstError, .latest)
    XCTAssertEqual(secondError, .latest)
    XCTAssertEqual(probe.loadCount, 1)

    let nextValue = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("fresh", probe: probe)
    )
    XCTAssertEqual(nextValue, "fresh")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testInvalidatingOneKeyReloadsItsWaiterOnlyAndRejectsLateValue() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10, cancelsAbandonedLoads: true)
    let first = LoadGate()
    let second = LoadGate()
    let probe = LoadProbe()
    let other = LoadProbe()
    let read = Task {
      try await cache.value(for: "a", validate: {}) {
        probe.loadCount += 1
        if probe.loadCount > 1 { return "new" }
        await first.wait()
        return "stale"
      }
    }
    let unrelated = Task {
      try await cache.value(for: "b", validate: {}) {
        other.loadCount += 1
        await second.wait()
        return "other"
      }
    }
    await first.waitForArrival()
    await second.waitForArrival()
    cache.invalidate("a")
    first.open()
    second.open()
    let fresh = try await read.value
    let unaffected = try await unrelated.value
    XCTAssertEqual(fresh, "new")
    XCTAssertEqual(cache.cachedValue(for: "a"), "new")
    XCTAssertEqual(unaffected, "other")
    XCTAssertEqual(other.loadCount, 1)
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testInvalidateAllDiscardsInFlightSuccessAndWaiterReloads() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    let read = Task {
      try await cache.value(for: "key", validate: {}) {
        probe.loadCount += 1
        guard probe.loadCount == 1 else { return "after-invalidation" }
        await gate.wait()
        return "before-invalidation"
      }
    }
    await gate.waitForArrival()

    cache.invalidateAll()
    gate.open()
    let value = try await read.value
    let cachedValue = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("unexpected", probe: probe)
    )

    XCTAssertEqual(value, "after-invalidation")
    XCTAssertEqual(cachedValue, "after-invalidation")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testFailureOfLoadInvalidatedWithCallerSessionReachesCallerWithoutReload() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let probe = LoadProbe()

    // 例如权限探测在加载内部刷新了会话：缓存随之失效、调用方校验不再通过，
    // 这次加载的原业务错误仍要交给调用方，而不是被重读或换成校验错误。
    do {
      _ = try await cache.value(
        for: "key",
        validate: {
          if probe.rejectsCaller { throw CoalescingCacheTestError.rejected }
        }
      ) {
        probe.loadCount += 1
        guard probe.loadCount == 1 else { return "unexpected-reload" }
        probe.rejectsCaller = true
        cache.invalidateAll()
        throw CoalescingCacheTestError.latest
      }
      XCTFail("The failure of the invalidated load must reach its waiter.")
    } catch {
      XCTAssertEqual(error as? CoalescingCacheTestError, .latest)
    }
    XCTAssertEqual(probe.loadCount, 1)
  }

  func testFailureOfLoadInvalidatedByMutationRereadsForStillValidCaller() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let staleGate = LoadGate()
    let probe = LoadProbe()

    let staleRefresh = Task {
      try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        probe.loadCount += 1
        await staleGate.wait()
        throw CoalescingCacheTestError.stale
      }
    }
    await staleGate.waitForArrival()

    // mutation 使缓存失效后，新的刷新先成功；旧刷新随后失败时，调用方应重读到新结果。
    cache.invalidateAll()
    let latest = try await cache.value(
      for: "key",
      forceRefresh: true,
      validate: {},
      load: countingLoad("latest", probe: probe)
    )
    staleGate.open()

    let staleCallerValue = try await staleRefresh.value
    XCTAssertEqual(latest, "latest")
    XCTAssertEqual(staleCallerValue, "latest")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testCancelledWaiterReceivesCancellationInsteadOfSharedFailure() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()

    let read = Task { () -> Error? in
      do {
        _ = try await cache.value(for: "key", validate: {}) {
          await gate.wait()
          throw CoalescingCacheTestError.latest
        }
        return nil
      } catch {
        return error
      }
    }
    await gate.waitForArrival()
    read.cancel()
    gate.open()

    let error = await read.value
    XCTAssertTrue(error is CancellationError)
  }

  func testCancelledWaiterExitsPromptlyWhileSharedLoadContinues() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    let cancelledCaller = Task { () -> Bool in
      defer { probe.cancelledCallerReturned = true }
      do {
        _ = try await cache.value(for: "key", validate: {}) {
          probe.loadCount += 1
          await gate.wait()
          return "shared"
        }
        return false
      } catch {
        return error is CancellationError
      }
    }
    await gate.waitForArrival()
    let remainingCaller = Task {
      try await cache.value(
        for: "key",
        validate: {},
        load: countingLoad("unexpected", probe: probe)
      )
    }
    await Task.yield()

    // 共享加载仍被挡住时取消一个调用方：它应立即退出，而不是等加载结束。
    cancelledCaller.cancel()
    for _ in 0..<100 where !probe.cancelledCallerReturned {
      await Task.yield()
    }
    XCTAssertTrue(probe.cancelledCallerReturned)
    gate.open()

    let wasCancelled = await cancelledCaller.value
    let remainingValue = try await remainingCaller.value
    let cachedValue = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("unexpected", probe: probe)
    )
    XCTAssertTrue(wasCancelled)
    XCTAssertEqual(remainingValue, "shared")
    XCTAssertEqual(cachedValue, "shared")
    XCTAssertEqual(probe.loadCount, 1)
  }

  func testCancelledSupersededWaiterStopsFollowingSuccessor() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let olderGate = LoadGate()
    let latestGate = LoadGate()
    let probe = LoadProbe()

    let olderCaller = Task { () -> Bool in
      defer { probe.cancelledCallerReturned = true }
      do {
        _ = try await cache.value(for: "key", validate: {}) {
          await olderGate.wait()
          return "older"
        }
        return false
      } catch {
        return error is CancellationError
      }
    }
    await olderGate.waitForArrival()
    let latest = Task {
      try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        await latestGate.wait()
        return "latest"
      }
    }
    await latestGate.waitForArrival()

    // 被取代的调用方取消、它自己的旧加载也结束后，不应继续等仍被挡住的后继强刷。
    olderCaller.cancel()
    olderGate.open()
    for _ in 0..<100 where !probe.cancelledCallerReturned {
      await Task.yield()
    }
    XCTAssertTrue(probe.cancelledCallerReturned)
    latestGate.open()

    let wasCancelled = await olderCaller.value
    let latestValue = try await latest.value
    XCTAssertTrue(wasCancelled)
    XCTAssertEqual(latestValue, "latest")
  }

  func testCancelledLoadAfterInvalidationReloadsForWaiter() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let probe = LoadProbe()

    let value = try await cache.value(for: "key", validate: {}) {
      probe.loadCount += 1
      guard probe.loadCount == 1 else { return "reloaded" }
      cache.invalidateAll()
      throw CancellationError()
    }

    XCTAssertEqual(value, "reloaded")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testInvalidateAllDropsCachedEntries() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let probe = LoadProbe()

    let initial = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("old", probe: probe)
    )
    cache.invalidateAll()
    let reloaded = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("new", probe: probe)
    )

    XCTAssertEqual(initial, "old")
    XCTAssertEqual(reloaded, "new")
    XCTAssertEqual(probe.loadCount, 2)
  }

  func testCachedReadDuringForcedRefreshKeepsCachedValueAndRefreshCompletes() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    _ = try await cache.value(for: "key", validate: {}) { "cached" }
    let refresh = Task {
      try await cache.value(for: "key", forceRefresh: true, validate: {}) {
        await gate.wait()
        return "refreshed"
      }
    }
    await gate.waitForArrival()

    let duringRefresh = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("unexpected", probe: probe)
    )
    gate.open()
    let refreshed = try await refresh.value
    let afterRefresh = try await cache.value(
      for: "key",
      validate: {},
      load: countingLoad("unexpected", probe: probe)
    )

    XCTAssertEqual(duringRefresh, "cached")
    XCTAssertEqual(refreshed, "refreshed")
    XCTAssertEqual(afterRefresh, "refreshed")
    XCTAssertEqual(probe.loadCount, 0)
  }

  func testValidationFailureStopsCallerWithoutStartingOrReturningLoad() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let gate = LoadGate()
    let probe = LoadProbe()

    do {
      _ = try await cache.value(
        for: "rejected-before-load",
        validate: { throw CoalescingCacheTestError.rejected },
        load: countingLoad("unexpected", probe: probe)
      )
      XCTFail("Validation failure must stop the caller before loading.")
    } catch {
      XCTAssertEqual(error as? CoalescingCacheTestError, .rejected)
    }
    XCTAssertEqual(probe.loadCount, 0)

    let read = Task {
      try await cache.value(
        for: "rejected-after-load",
        validate: {
          if probe.rejectsCaller { throw CoalescingCacheTestError.rejected }
        }
      ) {
        await gate.wait()
        return "loaded"
      }
    }
    await gate.waitForArrival()
    probe.rejectsCaller = true
    gate.open()

    do {
      _ = try await read.value
      XCTFail("Validation failure after loading must not return the loaded value.")
    } catch {
      XCTAssertEqual(error as? CoalescingCacheTestError, .rejected)
    }
  }

  func testCapacityEvictsEntryClosestToExpiry() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, String>(ttl: 10, capacity: 2, now: { clock.date })
    let probe = LoadProbe()

    _ = try await cache.value(for: "a", validate: {}, load: countingLoad("a1", probe: probe))
    clock.date += 1
    _ = try await cache.value(for: "b", validate: {}, load: countingLoad("b1", probe: probe))
    clock.date += 1
    // 访问续期后 a 比 b 更晚过期，容量满时应淘汰 b。
    _ = try await cache.value(for: "a", validate: {}, load: countingLoad("unexpected", probe: probe))
    _ = try await cache.value(for: "c", validate: {}, load: countingLoad("c1", probe: probe))

    let a = try await cache.value(for: "a", validate: {}, load: countingLoad("a2", probe: probe))
    let b = try await cache.value(for: "b", validate: {}, load: countingLoad("b2", probe: probe))

    XCTAssertEqual(a, "a1")
    XCTAssertEqual(b, "b2")
    XCTAssertEqual(probe.loadCount, 4)
  }

  /// 查到和没查到用各自的有效期，读取不续期。
  func testTTLForValueUsesTheLifetimeOfEachValue() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, String>(
      ttl: 60, capacity: 10, renewsTTLOnAccess: false,
      ttlForValue: { $0 == "miss" ? 10 : 100 }, now: { clock.date })
    let probe = LoadProbe()

    _ = try await cache.value(
      for: "miss", validate: {}, load: countingLoad("miss", probe: probe))
    clock.date += 11
    _ = try await cache.value(
      for: "miss", validate: {}, load: countingLoad("miss", probe: probe))
    XCTAssertEqual(probe.loadCount, 2, "没查到的值按 10 秒过期")

    _ = try await cache.value(
      for: "hit", validate: {}, load: countingLoad("hit", probe: probe))
    clock.date += 90
    _ = try await cache.value(
      for: "hit", validate: {}, load: countingLoad("hit", probe: probe))
    XCTAssertEqual(probe.loadCount, 3, "查到的值 90 秒后仍在有效期")
    clock.date += 11
    _ = try await cache.value(
      for: "hit", validate: {}, load: countingLoad("hit", probe: probe))
    XCTAssertEqual(probe.loadCount, 4, "查到的值按 100 秒过期")
  }

  func testUncachedAbsenceIsRevalidatedWithoutBecomingACacheHit() async throws {
    let cache = CoalescingCache<String, [Int]>(ttl: 60, capacity: 2, ttlForValue: { $0.isEmpty ? nil : 60 })
    let value = try await cache.value(for: "season", validate: {}) { [] }
    let absent = cache.observe(value, for: "season", allowUncached: true)
    XCTAssertFalse(absent.isSuperseded)
    _ = try await cache.value(for: "season", forceRefresh: true, validate: {}) { [] }
    XCTAssertNil(cache.cachedValue(for: "season"))
    XCTAssertFalse(absent.isRefreshFallback)
    _ = try await cache.value(for: "season", validate: {}) { [41] }
    XCTAssertTrue(absent.isSuperseded)
    XCTAssertEqual(cache.cachedValue(for: "season"), [41])
    XCTAssertTrue(cache.observe([], for: "season", allowUncached: true).isSuperseded)
  }

  func testObservedReadDistinguishesEvictionRefreshAndInvalidation() async throws {
    let cache = CoalescingCache<String, Int>(ttl: 60, capacity: 1)
    let first = try await cache.value(for: "a", validate: {}) { 1 }
    let read = cache.observe(first, for: "a")
    _ = try await cache.value(for: "b", validate: {}) { 2 }
    XCTAssertNil(cache.cachedValue(for: "a"))
    XCTAssertFalse(read.isSuperseded)
    XCTAssertFalse(read.isRefreshFallback)
    do {
      _ = try await cache.value(for: "a", forceRefresh: true, validate: {}) { throw URLError(.timedOut) }
      XCTFail("应返回刷新失败")
    } catch is URLError {}
    XCTAssertTrue(read.isRefreshFallback)
    _ = try await cache.value(for: "a", forceRefresh: true, validate: {}) { 1 }
    XCTAssertFalse(read.isRefreshFallback)
    XCTAssertFalse(read.isSuperseded)
    _ = try await cache.value(for: "a", forceRefresh: true, validate: {}) { 3 }
    XCTAssertTrue(read.isSuperseded)
    let updated = cache.observe(3, for: "a")
    _ = try await cache.value(for: "b", validate: {}) { 2 }
    cache.invalidate("a")
    XCTAssertTrue(updated.isSuperseded)
  }

  func testChangedPartitionReturnsCurrentReadWithoutLeavingEitherValueInCache() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    _ = try await cache.value(for: "key", validate: {}) { "old" }
    let current = try await cache.value(for: "key", forceRefresh: true, validate: {}, shouldStore: { false }) { "current" }
    XCTAssertEqual(current, "current")
    XCTAssertNil(cache.cachedValue(for: "key"))
  }

  /// 值为 nil 有效期时不存，也不覆盖这个键已有的值；本次结果照常返回给调用方。
  func testValueWithoutLifetimeIsNotStoredAndDoesNotOverwrite() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, String>(
      ttl: 60, capacity: 10, renewsTTLOnAccess: false,
      ttlForValue: { $0 == "skip" ? nil : 60 }, now: { clock.date })
    let probe = LoadProbe()

    _ = try await cache.value(
      for: "key", validate: {}, load: countingLoad("kept", probe: probe))
    let skipped = try await cache.value(for: "key", forceRefresh: true, validate: {}) {
      probe.loadCount += 1
      return "skip"
    }
    XCTAssertEqual(skipped, "skip")

    let cached = try await cache.value(
      for: "key", validate: {}, load: countingLoad("unexpected", probe: probe))
    XCTAssertEqual(cached, "kept", "空结果不覆盖已有的非空值")
    XCTAssertEqual(probe.loadCount, 2)
  }

  /// 只删一个键，不影响其他键，也不推进代际。
  func testRemoveCachedValueOnlyDropsThatKeysValue() async throws {
    let cache = CoalescingCache<String, String>(ttl: 60, capacity: 10)
    let probe = LoadProbe()

    _ = try await cache.value(for: "a", validate: {}, load: countingLoad("a1", probe: probe))
    _ = try await cache.value(for: "b", validate: {}, load: countingLoad("b1", probe: probe))
    cache.removeCachedValue(forKey: "a")

    let a = try await cache.value(for: "a", validate: {}, load: countingLoad("a2", probe: probe))
    let b = try await cache.value(for: "b", validate: {}, load: countingLoad("b2", probe: probe))
    XCTAssertEqual(a, "a2")
    XCTAssertEqual(b, "b1")
    XCTAssertEqual(probe.loadCount, 3)
  }

  /// 开着续期时按每个值自己的有效期续期，不回落基础 ttl。
  func testRenewalUsesTheLifetimeOfEachValue() async throws {
    let clock = TestClock()
    let cache = CoalescingCache<String, String>(
      ttl: 60, capacity: 10, renewsTTLOnAccess: true,
      ttlForValue: { $0 == "short" ? 5 : 100 }, now: { clock.date })
    let probe = LoadProbe()

    _ = try await cache.value(
      for: "short", validate: {}, load: countingLoad("short", probe: probe))
    clock.date += 4
    // 读取续期：按 5 秒续到第 9 秒，而不是基础 ttl 的 60 秒。
    _ = try await cache.value(
      for: "short", validate: {}, load: countingLoad("unexpected", probe: probe))
    clock.date += 6
    _ = try await cache.value(
      for: "short", validate: {}, load: countingLoad("short-again", probe: probe))
    XCTAssertEqual(probe.loadCount, 2, "续期后按值自己的 5 秒算，已经过期")

    _ = try await cache.value(
      for: "long", validate: {}, load: countingLoad("long", probe: probe))
    clock.date += 90
    let longValue = try await cache.value(
      for: "long", validate: {}, load: countingLoad("unexpected", probe: probe))
    XCTAssertEqual(longValue, "long")
    XCTAssertEqual(probe.loadCount, 3, "100 秒的值 90 秒后仍在有效期")
  }
}
