import XCTest

@testable import MoviePilot_TV

private struct TestItem: Identifiable, Equatable {
  let id: Int
}

private enum TestFailure: Error, LocalizedError {
  case expected
  case requestTimedOut
  case timedOut(String)

  var errorDescription: String? {
    switch self {
    case .expected:
      return "Expected test failure"
    case .requestTimedOut:
      return "Request timed out"
    case .timedOut(let description):
      return "Timed out waiting for \(description)"
    }
  }
}

private actor AsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    guard !isOpen else { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func open() {
    guard !isOpen else { return }
    isOpen = true
    let continuations = waiters
    waiters.removeAll()
    continuations.forEach { $0.resume() }
  }
}

private actor PageProbe {
  private var pages: [Int] = []
  private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

  func record(_ page: Int) {
    pages.append(page)
    resumeSatisfiedWaiters()
  }

  func snapshot() -> [Int] {
    pages
  }

  func waitForPageCount(_ count: Int) async {
    guard pages.count < count else { return }
    await withCheckedContinuation { continuation in
      waiters.append((count, continuation))
    }
  }

  private func resumeSatisfiedWaiters() {
    var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    for waiter in waiters {
      if pages.count >= waiter.count {
        waiter.continuation.resume()
      } else {
        remaining.append(waiter)
      }
    }

    waiters = remaining
  }
}

private func withTimeout<T: Sendable>(
  _ description: String,
  seconds: TimeInterval = 2,
  operation: @escaping @Sendable () async -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask {
      await operation()
    }
    group.addTask {
      try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
      throw TestFailure.timedOut(description)
    }

    let result = try await group.next()!
    group.cancelAll()
    return result
  }
}

/// 线程安全的失败提示计数：用于断言「同一轮失败只弹一次」。
private final class ErrorLimitNoticeProbe: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  func record() {
    lock.lock()
    value += 1
    lock.unlock()
  }
}

final class PaginatorTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  @MainActor
  func testPreparedFirstPageIsImmediateAndContinuesAtSecondPageUntilRefresh() async {
    var requestedPages: [Int] = []
    var seen = Set<Int>()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        requestedPages.append(page)
        return page == 2 ? [TestItem(id: 1), TestItem(id: 2)] : [TestItem(id: 3)]
      },
      processor: { items, incoming in
        let unique = incoming.filter { seen.insert($0.id).inserted }
        items.append(contentsOf: unique)
        return !unique.isEmpty
      },
      preparedFirstPage: [TestItem(id: 1)],
      onReset: { seen.removeAll() })

    XCTAssertEqual(paginator.items.map(\.id), [1])
    XCTAssertTrue(requestedPages.isEmpty)
    await paginator.loadMore(1)
    XCTAssertEqual(requestedPages, [2])
    XCTAssertEqual(paginator.items.map(\.id), [1, 2])
    await paginator.refresh()
    XCTAssertEqual(requestedPages, [2, 1])
    XCTAssertEqual(paginator.items.map(\.id), [3])
  }

  @MainActor
  func testListIDStaysStableButContentGenerationAdvancesAcrossRefresh() async {
    let first = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in [] },
      processor: { _, _ in false }
    )
    let second = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in [] },
      processor: { _, _ in false }
    )
    let firstListIdentity = first.listIdentity
    let firstListID = first.listID

    await first.refresh()

    XCTAssertEqual(first.listID, firstListID)
    XCTAssertNotEqual(first.listIdentity, firstListIdentity)
    XCTAssertGreaterThan(first.listIdentity.generation, firstListIdentity.generation)
    XCTAssertNotEqual(first.listIdentity, second.listIdentity)
  }

  @MainActor
  func testFocusOnlyOffersForwardBatchToServerWarmer() async throws {
    var offeredItemIDs: [Int] = []
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        page == 1 ? (1...5).map(TestItem.init(id:)) : []
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      },
      imageWarmURLsProvider: { item in
        offeredItemIDs.append(item.id)
        return [URL(string: "https://example.com/\(item.id).jpg")!]
      },
      imageWarmThreshold: 2
    )

    await paginator.refresh()
    await paginator.loadMore(1)
    await paginator.loadMore(2)
    await paginator.loadMore(1)

    XCTAssertEqual(offeredItemIDs, [2, 3, 4, 5])
  }
  
  // MARK: - 生命周期与任务取消测试

  /// 验证 `cancel` 能够使正在进行（In-Flight）的请求结果失效。
  /// 模拟：请求发起后卡住 -> 调用 cancel -> 请求最终完成并返回数据。
  /// 期望：返回的过时数据应被静默丢弃，不污染 items，并且加载状态应归位。
  @MainActor
  func testCancelInvalidatesInFlightResult() async throws {
    let probe = PageProbe()
    let gate = AsyncGate()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        await gate.wait()
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    let refreshTask = Task { @MainActor in
      await paginator.refresh()
    }

    try await withTimeout("first fetch to start") {
      await probe.waitForPageCount(1)
    }

    paginator.cancel()
    await gate.open()
    await refreshTask.value

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1])
    XCTAssertEqual(paginator.items, [])
    XCTAssertFalse(paginator.isLoading)
    XCTAssertFalse(paginator.isFirstLoading)
    XCTAssertFalse(paginator.isLoadingMore)
  }

  // MARK: - 游标控制测试

  /// 验证在进行加载时调用 `advancePageCursor` 能正确取消当前卡住的请求，
  /// 并使用位移后的新游标重新发起下一次加载。
  @MainActor
  func testAdvancePageCursorRestartsCancelledInFlightLoadWithShiftedPage() async throws {
    let probe = PageProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)

        if page == 1 {
          while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          throw CancellationError()
        }

        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    let refreshTask = Task { @MainActor in
      await paginator.refresh()
    }

    try await withTimeout("initial page request") {
      await probe.waitForPageCount(1)
    }

    paginator.advancePageCursor(by: 1)

    try await withTimeout("restart page request") {
      await probe.waitForPageCount(2)
    }

    await refreshTask.value

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1, 2])
    XCTAssertEqual(paginator.items, [TestItem(id: 2)])
    XCTAssertFalse(paginator.isLoading)
  }

  /// 验证在加载中调用 `rewindPageCursor` 会重启请求，且遇到之前已有的重复页面时
  /// 能够借助去重逻辑跳过，并自动继续拉取到新的有效页面。
  @MainActor
  func testRewindPageCursorRestartsAndScansPastDuplicatePage() async throws {
    let probe = PageProbe()
    var hasBlockedPageTwo = false
    var seenIds = Set<Int>()

    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)

        if page == 2, !hasBlockedPageTwo {
          hasBlockedPageTwo = true
          while !Task.isCancelled {
            try await Task.sleep(nanoseconds: 1_000_000)
          }
          throw CancellationError()
        }

        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        let uniqueItems = newItems.filter { seenIds.insert($0.id).inserted }
        items.append(contentsOf: uniqueItems)
        return !uniqueItems.isEmpty
      }
    )

    await paginator.refresh()
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])

    let loadMoreTask = Task { @MainActor in
      await paginator.loadMore()
    }

    try await withTimeout("blocked page 2 request") {
      await probe.waitForPageCount(2)
    }

    paginator.rewindPageCursor(by: 1)

    try await withTimeout("rewound duplicate page and replacement page") {
      await probe.waitForPageCount(4)
    }

    await loadMoreTask.value

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1, 2, 1, 2])
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)])
    XCTAssertTrue(paginator.hasMore)
    XCTAssertFalse(paginator.isLoading)
  }

  // MARK: - 错误状态记录与恢复测试

  /// 验证正常业务错误被触发时能正确拦截并在随后的成功重试中清空状态。
  @MainActor
  func testErrorStateClearsAfterSuccessfulRetry() async {
    var shouldFail = true
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        if shouldFail {
          shouldFail = false
          throw TestFailure.expected
        }
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()

    XCTAssertTrue(paginator.hasError)
    XCTAssertNotNil(paginator.lastError)
    XCTAssertTrue(paginator.hasMore)

    await paginator.loadMore()

    XCTAssertFalse(paginator.hasError)
    XCTAssertNil(paginator.lastError)
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
    XCTAssertTrue(paginator.hasMore)
  }

  /// 验证网络超时错误被捕获并在随后的成功重试中清空状态。
  @MainActor
  func testTimeoutErrorIsRecordedAndClearsAfterSuccessfulRetry() async {
    var shouldTimeout = true
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        if shouldTimeout {
          shouldTimeout = false
          throw APIError.networkError(URLError(.timedOut))
        }
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()

    XCTAssertTrue(paginator.hasError)
    XCTAssertNotNil(paginator.lastError)
    XCTAssertEqual(paginator.loadFailureReason, "服务器暂时没有响应，请稍后再试")
    XCTAssertTrue(paginator.hasMore)
    XCTAssertEqual(paginator.items, [])

    await paginator.loadMore()

    XCTAssertFalse(paginator.hasError)
    XCTAssertNil(paginator.lastError)
    XCTAssertNil(paginator.loadFailureReason)
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
  }

  /// 验证在发生3次连续错误后，分页器会自动停止并锁定 `hasMore = false`。
  @MainActor
  func testStopsAfterThreeConsecutiveErrors() async {
    await checkErrorLimit(TestFailure.expected, expectedMessage: "加载数据失败，请重试。")
    await checkErrorLimit(
      AuthenticationRecoveryFailure(underlying: APIError.httpStatus(statusCode: 429, message: nil)),
      expectedMessage: "请求过于频繁，请稍后再试")
  }

  @MainActor
  private func checkErrorLimit(_ failure: Error, expectedMessage: String) async {
    var requestCount = 0
    let notificationManager = NotificationManager(manager: fixtureClient.fixtureManager)
    let otherManager = APIService.isolatedManager()
    let unrelated = NotificationManager(manager: otherManager)
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        requestCount += 1
        throw failure
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    await paginator.loadMore()
    XCTAssertFalse(notificationManager.isShowing)
    await paginator.loadMore()
    await paginator.loadMore()

    XCTAssertEqual(requestCount, 3)
    XCTAssertTrue(paginator.hasError)
    XCTAssertNotNil(paginator.lastError)
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(paginator.items, [])
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
    XCTAssertFalse(unrelated.isShowing, "只有所属会话接收分页失败")
    XCTAssertTrue(notificationManager.isShowing)
    XCTAssertEqual(notificationManager.message, expectedMessage)
  }

  // MARK: - 数据去重与并发隔离测试

  /// 验证在反复拉取到仅含重复数据的页面时，分页器扫描达到次数限制后会主动停止。
  @MainActor
  func testDuplicateOnlyPagesDoNotAppendAndStopAfterScanLimit() async {
    let probe = PageProbe()
    var seenIds = Set<Int>()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        return [TestItem(id: 1)]
      },
      processor: { items, newItems in
        let uniqueItems = newItems.filter { seenIds.insert($0.id).inserted }
        items.append(contentsOf: uniqueItems)
        return !uniqueItems.isEmpty
      }
    )

    await paginator.refresh()
    await paginator.loadMore()

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1, 2, 3])
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
    XCTAssertFalse(paginator.hasMore)
    XCTAssertFalse(paginator.hasError)
    XCTAssertNil(paginator.lastError)
  }

  /// 验证并发情况下，如果旧的 refresh 请求延迟返回，新的 refresh 结果不会被污染。
  /// (依靠 generation 世代隔离策略)
  @MainActor
  func testRefreshInvalidatesOlderRefreshThatCompletesLater() async throws {
    let probe = PageProbe()
    let oldRefreshGate = AsyncGate()
    var fetchCount = 0

    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        fetchCount += 1

        if fetchCount == 1 {
          await oldRefreshGate.wait()
          return [TestItem(id: 100)]
        }

        return [TestItem(id: 200)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    let oldRefreshTask = Task { @MainActor in
      await paginator.refresh()
    }

    try await withTimeout("old refresh fetch to start") {
      await probe.waitForPageCount(1)
    }

    let newRefreshTask = Task { @MainActor in
      await paginator.refresh()
    }

    try await withTimeout("new refresh fetch to start") {
      await probe.waitForPageCount(2)
    }

    await oldRefreshGate.open()
    await oldRefreshTask.value
    await newRefreshTask.value

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1, 1])
    XCTAssertEqual(paginator.items, [TestItem(id: 200)])
    XCTAssertFalse(paginator.isLoading)
  }

  /// 验证释放 `Paginator` 时，正在进行的异步加载任务会被正确取消。
  @MainActor
  func testDeinitCancelsInFlightTask() async throws {
    let probe = PageProbe()
    let gate = AsyncGate()
    var paginator: Paginator<TestItem>? = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        await gate.wait()
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    let refreshTask = Task { @MainActor in
      await paginator?.refresh()
    }

    try await withTimeout("fetch to start") {
      await probe.waitForPageCount(1)
    }

    // 释放 paginator，deinit 应取消 in-flight task
    paginator = nil

    // 打开 gate 让 fetcher 可以完成（如果未被取消的话）
    await gate.open()
    // refreshTask 中的 await paginator?.refresh() 在 paginator 为 nil 后
    // 可选链返回 Void，不会崩溃
    await refreshTask.value

    let requestedPages = await probe.snapshot()
    XCTAssertEqual(requestedPages, [1], "deinit 应取消 in-flight 加载，不应请求额外页面")
  }

  /// 验证在快速的 `cancel` 和 `refresh` 循环调用下，不会崩溃或产生异常状态。
  @MainActor
  func testRapidCancelRefreshCycleDoesNotCrash() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        try await Task.sleep(nanoseconds: 10_000_000)
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    for _ in 0..<10 {
      paginator.cancel()
      await paginator.refresh()
    }

    XCTAssertFalse(paginator.isLoading)
    XCTAssertFalse(paginator.hasError)
    XCTAssertNotNil(paginator.items.first)
  }

  /// 验证在空闲状态下调用 `cancel()` 是无副作用的操作 (no-op)。
  @MainActor
  func testCancelWhenIdleIsNoOp() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in [TestItem(id: page)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
    XCTAssertFalse(paginator.isLoading)

    paginator.cancel()

    XCTAssertFalse(paginator.isLoading)
    XCTAssertFalse(paginator.isFirstLoading)
    XCTAssertFalse(paginator.isLoadingMore)
  }

  /// 验证调用 `cancel()` 不会清空已经加载的 items 列表。
  @MainActor
  func testCancelPreservesExistingItems() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in [TestItem(id: page)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    await paginator.loadMore()
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)])

    paginator.cancel()

    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)], "cancel 不应清空 items")
  }

  /// 验证在 `refresh` 中，如果 API 返回重复的数据，能够被正确去重。
  @MainActor
  func testRefreshDeduplicatesItems() async {
    var seenIds = Set<Int>()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        // 总是返回相同内容
        return [TestItem(id: 1), TestItem(id: 2)]
      },
      processor: { items, newItems in
        let uniqueItems = newItems.filter { seenIds.insert($0.id).inserted }
        items.append(contentsOf: uniqueItems)
        return !uniqueItems.isEmpty
      }
    )

    await paginator.refresh()
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)])

    await paginator.loadMore()
    // 第二页返回相同内容，processor 去重后返回 false，扫描后停止
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)], "重复内容不应追加")
    XCTAssertFalse(paginator.hasMore)
  }

  /// 验证当 fetcher 抛出网络超时错误时，错误状态会被正确记录。
  @MainActor
  func testNetworkTimeoutErrorRecorded() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        throw TestFailure.requestTimedOut
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()

    XCTAssertTrue(paginator.hasError)
    XCTAssertTrue(paginator.lastError is TestFailure, "lastError 应记录超时错误")
    if case .requestTimedOut = paginator.lastError as? TestFailure {
      // 正确
    } else {
      XCTFail("lastError 应为 .requestTimedOut 类型")
    }
  }

  /// 验证通过 `refresh()` 触发重置时，会正确清除所有之前的错误状态。
  @MainActor
  func testRefreshClearsPreviousErrorState() async {
    var failCount = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        if failCount < 3 {
          failCount += 1
          throw TestFailure.expected
        }
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    // 触发连续错误
    await paginator.refresh()
    await paginator.loadMore()
    await paginator.loadMore()
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore)

    // refresh 会调用 reset()，应清除所有状态
    await paginator.refresh()

    XCTAssertFalse(paginator.hasError, "refresh (reset) 后应清除 hasError")
    XCTAssertNil(paginator.lastError, "refresh (reset) 后应清除 lastError")
    XCTAssertTrue(paginator.hasMore, "refresh (reset) 后应重置 hasMore")
    XCTAssertEqual(paginator.items, [TestItem(id: 1)], "refresh 后应成功加载")
  }

  /// 验证当 fetcher 返回空数组时，`hasMore` 会被正确置为 false，并停止后续加载。
  @MainActor
  func testEmptyResponseStopsLoading() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in [] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()

    XCTAssertEqual(paginator.items, [])
    XCTAssertFalse(paginator.hasMore, "空响应后 hasMore 应为 false")
    XCTAssertFalse(paginator.isLoading)
    XCTAssertFalse(paginator.hasError)
  }

  /// 验证在进行多次加载时，请求的页码是严格按顺序递增的。
  @MainActor
  func testPageNumbersIncrementSequentially() async {
    let probe = PageProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    await paginator.loadMore()
    await paginator.loadMore()

    let pages = await probe.snapshot()
    XCTAssertEqual(pages, [1, 2, 3])
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2), TestItem(id: 3)])
  }

  /// 验证在成功加载后，连续错误计数器会被重置，防止与历史错误累加。
  @MainActor
  func testConsecutiveErrorCountResetsAfterSuccess() async {
    var failCount = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        if failCount > 0 && failCount < 3 {
          failCount += 1
          throw TestFailure.expected
        }
        failCount += 1
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    // 第1次 refresh 成功（failCount 从 0→1，不抛错）
    await paginator.refresh()
    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
    XCTAssertFalse(paginator.hasError)

    // 第2次 loadMore 失败（failCount 从 1→2），但只有1次连续错误
    await paginator.loadMore()
    XCTAssertTrue(paginator.hasError)
    XCTAssertTrue(paginator.hasMore, "仅1次连续错误不应停止加载")

    // 第3次 loadMore 失败（failCount 从 2→3），2次连续错误
    await paginator.loadMore()
    XCTAssertTrue(paginator.hasError)
    XCTAssertTrue(paginator.hasMore, "2次连续错误不应停止加载")

    // 第4次 loadMore 成功（failCount 从 3→4，不抛错），错误计数应重置
    await paginator.loadMore()
    XCTAssertFalse(paginator.hasError, "成功后错误状态应清除")
    XCTAssertEqual(paginator.items, [TestItem(id: 1), TestItem(id: 2)])
  }

  /// 验证在空闲状态下调用 `advancePageCursor` 只会移动页码游标，不触发实际的网络请求。
  @MainActor
  func testAdvancePageCursorWhenIdleOnlyShiftsCursor() async {
    let probe = PageProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        await probe.record(page)
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    let pagesAfterRefresh = await probe.snapshot()
    XCTAssertEqual(pagesAfterRefresh, [1])

    // 空闲时推进2页
    paginator.advancePageCursor(by: 2)

    // 没有触发新请求
    let pagesAfterAdvance = await probe.snapshot()
    XCTAssertEqual(pagesAfterAdvance, [1], "空闲时 advancePageCursor 不应触发请求")

    // 后续 loadMore 应从第4页开始（refresh 加了第1页 → page=2，advance +2 → page=4）
    await paginator.loadMore()
    let pagesAfterLoadMore = await probe.snapshot()
    XCTAssertEqual(pagesAfterLoadMore, [1, 4], "loadMore 应从推进后的页码开始")
  }

  /// 验证在空闲状态下调用 `rewindPageCursor` 只会回退页码游标并重置 `hasMore`，不触发请求。
  @MainActor
  func testRewindPageCursorWhenIdleOnlyShiftsCursor() async {
    var page = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        page += 1
        return [TestItem(id: page)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    await paginator.loadMore()
    XCTAssertEqual(paginator.items.count, 2)

    // 空闲时回退1页
    paginator.rewindPageCursor(by: 1)

    // 没有崩溃或异常状态
    XCTAssertFalse(paginator.isLoading)
    XCTAssertTrue(paginator.hasMore, "rewindPageCursor 应重置 hasMore")
  }

  /// 验证在分页器发生重置操作时，传入的 `onReset` 闭包会被正确回调。
  @MainActor
  func testOnResetCallbackInvokedOnRefresh() async {
    var resetCount = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in [TestItem(id: page)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      },
      onReset: { resetCount += 1 }
    )

    await paginator.refresh()
    XCTAssertEqual(resetCount, 1, "首次 refresh 应触发 onReset")

    await paginator.refresh()
    XCTAssertEqual(resetCount, 2, "第二次 refresh 应再次触发 onReset")
  }

  /// 验证调用 `loadMore(itemId)` 时，如果目标项未达到预设的加载阈值，会自动跳过加载。
  @MainActor
  func testLoadMoreSkipsWhenItemBelowThreshold() async {
    let probe = PageProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 5,
      fetcher: { page in
        await probe.record(page)
        return (1...10).map { TestItem(id: page * 100 + $0) }
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    let pagesAfterRefresh = await probe.snapshot()
    XCTAssertEqual(pagesAfterRefresh, [1])

    // 传入列表第一个 item 的 id，远未到达阈值位置
    let firstItemId = paginator.items.first!.id
    await paginator.loadMore(firstItemId)

    let pagesAfterLoadMore = await probe.snapshot()
    XCTAssertEqual(pagesAfterLoadMore, [1], "未到阈值位置时 loadMore 不应触发请求")
  }

  /// 验证调用 `advancePageCursor` 并传入 0 或负数值时，该无效操作会被忽略。
  @MainActor
  func testAdvancePageCursorWithZeroOrNegativeIsNoOp() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in [TestItem(id: page)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    let itemCountBefore = paginator.items.count

    paginator.advancePageCursor(by: 0)
    paginator.advancePageCursor(by: -1)

    await paginator.loadMore()
    XCTAssertEqual(paginator.items.count, itemCountBefore + 1, "无效 advance 不应影响页码")
  }

  /// 验证调用 `rewindPageCursor` 并传入 0 或负数值时，该无效操作会被忽略。
  @MainActor
  func testRewindPageCursorWithZeroOrNegativeIsNoOp() async {
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in [TestItem(id: page)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()

    paginator.rewindPageCursor(by: 0)
    paginator.rewindPageCursor(by: -1)

    XCTAssertFalse(paginator.isLoading)
  }

  // MARK: - total 判终

  @MainActor
  private func totalPaginator(
    probe: CursorProbe,
    response: @escaping @MainActor (PageCursor) -> PaginatedBatch<TestItem>
  ) -> Paginator<TestItem> {
    Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        return response(cursor)
      },
      processor: { items, newItems in
        let known = Set(items.map(\.id))
        let unique = newItems.filter { !known.contains($0.id) }
        items.append(contentsOf: unique)
        return !unique.isEmpty
      }
    )
  }

  /// 累计返回条数达到 total 时到底：不再多发一次空请求，并公布 total。
  @MainActor
  func testReachingTotalStopsWithoutExtraRequest() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      PaginatedBatch(
        items: [TestItem(id: cursor.offset), TestItem(id: cursor.offset + 1)], total: 4)
    }

    await paginator.refresh()
    XCTAssertTrue(paginator.hasMore)
    XCTAssertEqual(paginator.total, 4)
    await paginator.loadMore()
    XCTAssertFalse(paginator.hasMore, "累计 4 条已覆盖 total=4")
    await paginator.loadMore()

    XCTAssertEqual(probe.cursors, [PageCursor(page: 1, offset: 0), PageCursor(page: 2, offset: 2)])
    XCTAssertEqual(paginator.items.count, 4)
    XCTAssertFalse(paginator.hasError)
  }

  /// 某批返回不足请求条数时，偏移按实际条数推进，不跳过剩余条目、不提前判到底。
  @MainActor
  func testShortBatchAdvancesOffsetByActualCount() async {
    let probe = CursorProbe()
    let total = 7
    let paginator = totalPaginator(probe: probe) { cursor in
      // 服务端每次只给 1~3 条（少于请求的 10 条）。
      let count = min(cursor.page == 1 ? 1 : 3, total - cursor.offset)
      return PaginatedBatch(
        items: (cursor.offset..<cursor.offset + count).map { TestItem(id: $0) }, total: total)
    }

    await paginator.refresh()
    XCTAssertTrue(paginator.hasMore, "只返回 1 条、total=7，还没到底")
    while paginator.hasMore {
      await paginator.loadMore()
    }

    XCTAssertEqual(paginator.items.map(\.id), Array(0..<7))
    XCTAssertEqual(probe.cursors.map(\.offset), [0, 1, 4])
  }

  /// 去重丢掉的条目仍计入偏移：下一批从服务端的下一个位置开始，不与上一批重叠。
  @MainActor
  func testDeduplicatedItemsStillAdvanceOffset() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      switch cursor.offset {
      case 0: return PaginatedBatch(items: [TestItem(id: 1), TestItem(id: 2)], total: 5)
      case 2: return PaginatedBatch(items: [TestItem(id: 2), TestItem(id: 3)], total: 5)
      default: return PaginatedBatch(items: [TestItem(id: 4)], total: 5)
      }
    }

    await paginator.refresh()
    await paginator.loadMore()
    await paginator.loadMore()

    XCTAssertEqual(probe.cursors.map(\.offset), [0, 2, 4])
    XCTAssertEqual(paginator.items.map(\.id), [1, 2, 3, 4])
    XCTAssertFalse(paginator.hasMore)
  }

  /// 加载更多连续失败到上限后 `hasMore` 变成 false；用户手动重试能恢复加载。
  @MainActor
  func testRetryAfterErrorResumesAfterErrorLimit() async {
    let probe = CursorProbe()
    var failsAfterFirstPage = true
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page >= 2, failsAfterFirstPage { throw TestFailure.expected }
        return PaginatedBatch(items: [TestItem(id: cursor.page)], total: 3)
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore, "连续失败 3 次后停止加载")
    await paginator.loadMore()
    XCTAssertEqual(probe.cursors.count, 4, "到上限后普通加载更多不再发请求")

    failsAfterFirstPage = false
    await paginator.retryAfterError()
    XCTAssertEqual(paginator.items.map(\.id), [1, 2])
    XCTAssertFalse(paginator.hasError)
    XCTAssertTrue(paginator.hasMore)
    XCTAssertEqual(probe.cursors.last, PageCursor(page: 2, offset: 1))
  }

  /// 网格触底：失败到上限后 `loadMore` 不再请求，`loadMoreOrRetryAfterError` 在下一次触底自动恢复；
  /// 正常状态下它与 `loadMore` 同一条路径，不额外多发请求。
  @MainActor
  func testLoadMoreOrRetryAfterErrorResumesAtTail() async throws {
    let probe = CursorProbe()
    var failsAfterFirstPage = true
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page >= 2, failsAfterFirstPage { throw TestFailure.expected }
        return PaginatedBatch(items: [TestItem(id: cursor.page)], total: 3)
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore, "连续失败 3 次后停止加载")

    failsAfterFirstPage = false
    await paginator.loadMoreOrRetryAfterError()
    XCTAssertEqual(paginator.items.map(\.id), [1, 2], "触底自动恢复并从当前游标继续")
    XCTAssertFalse(paginator.hasError)

    await paginator.loadMoreOrRetryAfterError()
    XCTAssertEqual(paginator.items.map(\.id), [1, 2, 3], "正常状态走 loadMore，不多发空请求")
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(probe.cursors.count, 6)
  }

  /// 网格错误态下的触底重试也遵守分页器自己的阈值：焦点落在离尾部更远的位置不发请求。
  @MainActor
  func testLoadMoreOrRetryAfterErrorHonorsThreshold() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 2,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page >= 2 { throw TestFailure.expected }
        return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore)

    let before = probe.cursors.count
    await paginator.loadMoreOrRetryAfterError(paginator.items.first?.id)
    XCTAssertEqual(probe.cursors.count, before, "离尾部还远，错误态也不重试")

    await paginator.loadMoreOrRetryAfterError(paginator.items.last?.id)
    XCTAssertEqual(probe.cursors.count, before + 1, "触底才重试")
  }

  /// 自动重试有冷却：同一次断网只重发一次、不反复弹提示；冷却过后触底即可恢复。
  @MainActor
  func testAutoRetryCoolsDownAndRecovers() async throws {
    let notices = ErrorLimitNoticeProbe()
    let token = NotificationCenter.default.addObserver(
      forName: .paginatorDidReachErrorLimit, object: nil, queue: nil
    ) { _ in notices.record() }
    defer { NotificationCenter.default.removeObserver(token) }

    let probe = CursorProbe()
    var fails = true
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        if fails { throw TestFailure.expected }
        return PaginatedBatch(items: [TestItem(id: 4)], total: 10)
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore, "连续失败 3 次后停止加载")

    let beforeAutoRetry = probe.cursors.count
    await paginator.loadMoreOrRetryAfterError()
    XCTAssertEqual(probe.cursors.count, beforeAutoRetry + 1, "到上限后自动重试一次")
    XCTAssertFalse(paginator.hasMore, "自动重试也失败后回到停止状态")

    let afterAutoRetry = probe.cursors.count
    for _ in 0..<3 { await paginator.loadMoreOrRetryAfterError() }
    XCTAssertEqual(probe.cursors.count, afterAutoRetry, "冷却期内不再重发")
    XCTAssertEqual(notices.count, 1, "同一轮失败只弹一次失败提示")

    // 冷却过后网络恢复：再触底就能继续，不需要退出页面。
    paginator.autoRetryCooldown = 0
    fails = false
    await paginator.loadMoreOrRetryAfterError()
    XCTAssertEqual(paginator.items.map(\.id), [1, 2, 3, 4])
    XCTAssertFalse(paginator.hasError)
  }

  /// 自动重试在途被 refresh() 取代：旧一轮不能把新一轮的 hasMore 写回 false。
  @MainActor
  func testAutoRetryDoesNotClobberAfterRefresh() async throws {
    let probe = CursorProbe()
    var holds = false
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        if holds {
          try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore)

    holds = true
    let autoRetry = Task { await paginator.loadMoreOrRetryAfterError() }
    let deadline = Date().addingTimeInterval(2)
    while !paginator.isLoading, Date() < deadline {
      try await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTAssertTrue(paginator.isLoading, "自动重试没有进入在途状态")

    await paginator.refresh()
    await autoRetry.value

    XCTAssertFalse(paginator.hasError, "新一轮首屏成功")
    XCTAssertTrue(paginator.hasMore, "旧一轮没有把新一轮的 hasMore 写回 false")
    XCTAssertEqual(paginator.items.map(\.id), [1, 2, 3])
  }

  /// 分页器被替换（换搜索词、换分类）后，排队中的触底任务不再启动。
  @MainActor
  func testQueuedAutoRetryDoesNotStartAfterReset() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    let queued = paginator.startLoadMoreOrRetryAfterError()
    await paginator.refresh()
    await queued.value

    XCTAssertEqual(probe.cursors.count, 1, "只有新一轮自己的请求，排队任务没有启动")
  }

  /// 冷却到期的一次性检查：不需要新的焦点事件也能再试一次，而且只试一次。
  @MainActor
  func testCooldownWakeUpRetriesOnceWithoutNewFocus() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        probe.backgroundRequests.append(SessionOperation.isBackground)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertTrue(paginator.hasError)
    XCTAssertFalse(paginator.hasMore)

    paginator.scheduledAutoRetryEnabled = true
    paginator.autoRetryCooldown = 0.05
    await paginator.loadMoreOrRetryAfterError()
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(probe.backgroundRequests.last, false, "主动触底可以重启恢复")
    let afterAutoRetry = probe.cursors.count

    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, afterAutoRetry + 1, "冷却到期自动再试一次")
    XCTAssertEqual(probe.backgroundRequests.last, true, "定时重试不能重启已暂停的认证恢复")
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, afterAutoRetry + 1, "只试一次，不会变成后台轮询")
  }

  /// 普通加载首次进入错误终态就排一次恢复检查：用户不再移动焦点也能恢复。
  @MainActor
  func testCooldownWakeUpAfterFirstErrorTerminalWithoutFocus() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    paginator.scheduledAutoRetryEnabled = true
    paginator.autoRetryCooldown = 0.05
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertFalse(paginator.hasMore)
    let atLimit = probe.cursors.count

    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit + 1, "终态后自动补一次重试")
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit + 1, "只补一次")
  }

  /// 定时重试遵守页面活动状态：页面切走后不再补请求。
  @MainActor
  func testCooldownWakeUpRespectsPageActivity() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    paginator.scheduledAutoRetryEnabled = true
    paginator.autoRetryCooldown = 0.05
    for _ in 0..<3 { await paginator.loadMore() }
    paginator.isAutoRetryWakeUpAllowed = false
    let atLimit = probe.cursors.count

    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit, "页面不活跃时不补请求")
  }

  /// 未显式启用定时重试的分页器（手动重试的页面）不会在错误终态后补请求。
  @MainActor
  func testScheduledAutoRetryIsOffByDefault() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    paginator.autoRetryCooldown = 0.05
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertFalse(paginator.hasMore)
    let atLimit = probe.cursors.count

    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit, "默认不安排定时重试")
  }

  /// 到点的检查遇到页面失活会被丢弃；页面重新活跃时补一次恢复，且只补一次。
  @MainActor
  func testWakeUpDroppedWhileInactiveRetriesOnReactivate() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    paginator.scheduledAutoRetryEnabled = true
    paginator.autoRetryCooldown = 0.05
    paginator.isAutoRetryWakeUpAllowed = false
    for _ in 0..<3 { await paginator.loadMore() }
    XCTAssertFalse(paginator.hasMore)
    let atLimit = probe.cursors.count

    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit, "页面不活跃时到点不补请求")

    paginator.isAutoRetryWakeUpAllowed = true
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit + 1, "重新活跃后补一次")
    try await Task.sleep(nanoseconds: 300_000_000)
    XCTAssertEqual(probe.cursors.count, atLimit + 1, "只补一次")
  }

  /// 用户主动自动重试会撤销终态排期，不会在旧窗口再补一次。
  @MainActor
  func testManualAutoRetryCancelsScheduledWakeUp() async throws {
    let probe = CursorProbe()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      cursorFetcher: { cursor in
        probe.cursors.append(cursor)
        if cursor.page == 1 {
          return PaginatedBatch(items: (1...3).map { TestItem(id: $0) }, total: 10)
        }
        throw TestFailure.expected
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      }
    )

    await paginator.refresh()
    paginator.scheduledAutoRetryEnabled = true
    paginator.autoRetryCooldown = 0.2
    for _ in 0..<3 { await paginator.loadMore() }
    let atLimit = probe.cursors.count

    await paginator.loadMoreOrRetryAfterError()
    try await Task.sleep(nanoseconds: 600_000_000)
    XCTAssertEqual(
      probe.cursors.count, atLimit + 2, "手动一次 + 重排一次；终态那次排期已被撤销")
  }

  /// 没有错误时手动重试不发请求：成功到底的列表不会被重新打开。
  @MainActor
  func testRetryAfterErrorIgnoresSuccessfulEnd() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      PaginatedBatch(items: [TestItem(id: cursor.offset)], total: 1)
    }

    await paginator.refresh()
    XCTAssertFalse(paginator.hasMore)
    await paginator.retryAfterError()
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(probe.cursors.count, 1)
  }

  /// 有 total 时整批都是已见过的条目也不判到底：偏移照样推进，继续向后取到新内容为止。
  @MainActor
  func testDuplicateBatchesDoNotEndListBeforeTotal() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      // 偏移 10、20 两批都是第一批的重复，偏移 30 才有新评论。
      let base = (cursor.offset == 10 || cursor.offset == 20) ? 0 : cursor.offset
      return PaginatedBatch(items: (base..<base + 10).map { TestItem(id: $0) }, total: 40)
    }

    await paginator.refresh()
    XCTAssertEqual(paginator.items.count, 10)
    await paginator.loadMore()

    XCTAssertEqual(probe.cursors.map(\.offset), [0, 10, 20, 30])
    XCTAssertEqual(paginator.items.map(\.id), Array(0..<10) + Array(30..<40))
    XCTAssertFalse(paginator.hasMore, "累计 40 条达到 total")
    XCTAssertFalse(paginator.hasError)
  }

  /// 上游一直返回重复条目时，有 total 也只再向后找 3 批：连续 3 批都是已知条目就判到底，
  /// 之后移动焦点不再发请求。
  @MainActor
  func testPersistentDuplicatesEndAfterThreeBatches() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { _ in
      PaginatedBatch(items: (0..<10).map { TestItem(id: $0) }, total: 1000)
    }

    await paginator.refresh()
    XCTAssertEqual(probe.cursors.count, 1)

    await paginator.loadMore()
    XCTAssertEqual(probe.cursors.map(\.offset), [0, 10, 20, 30])
    XCTAssertFalse(paginator.hasMore, "连续 3 批重复，按到底处理")
    XCTAssertFalse(paginator.isLoading)
    XCTAssertFalse(paginator.hasError)

    await paginator.loadMore()
    XCTAssertEqual(probe.cursors.count, 4)
    XCTAssertEqual(paginator.items.count, 10)
  }

  /// 重复批次按「连续」计数：中间取到新内容就清零，不会因为全程累计的重复批次而提前判到底。
  @MainActor
  func testDuplicateBatchCountResetsAfterNewContent() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      // 偏移 10、20 与 40、50 都是重复批次，30 与 60 有新内容。
      let duplicates: Set<Int> = [10, 20, 40, 50]
      let base = duplicates.contains(cursor.offset) ? 0 : cursor.offset
      return PaginatedBatch(items: (base..<base + 10).map { TestItem(id: $0) }, total: 70)
    }

    await paginator.refresh()
    await paginator.loadMore()
    XCTAssertEqual(paginator.items.count, 20)
    XCTAssertTrue(paginator.hasMore)

    await paginator.loadMore()
    XCTAssertEqual(probe.cursors.map(\.offset), [0, 10, 20, 30, 40, 50, 60])
    XCTAssertEqual(paginator.items.count, 30)
    XCTAssertFalse(paginator.hasMore, "累计 70 条达到 total")
    XCTAssertFalse(paginator.hasError)
  }

  /// 后续批次声明的 total 比累计已返回的条数还少（后端缺 total 时回填成本批条数）时不可信：
  /// 不据此提前判到底，沿用此前的 total，之后仍按原 total 到底。
  @MainActor
  func testLaterSmallerTotalDoesNotEndListEarly() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      let items = (cursor.offset..<cursor.offset + 10).map { TestItem(id: $0) }
      return PaginatedBatch(items: items, total: cursor.offset == 10 ? 10 : 30)
    }

    await paginator.refresh()
    await paginator.loadMore()
    XCTAssertEqual(paginator.items.count, 20)
    XCTAssertTrue(paginator.hasMore, "第二批 total=10 少于已返回的 20 条，不能判到底")
    XCTAssertEqual(paginator.total, 30)

    await paginator.loadMore()
    XCTAssertEqual(probe.cursors.map(\.offset), [0, 10, 20])
    XCTAssertFalse(paginator.hasMore, "累计 30 条达到原 total")
  }

  /// `startRefresh()` 返回时已处于首屏加载中；任务开始前被取消则不再发请求。
  @MainActor
  func testStartRefreshEntersFirstLoadingSynchronously() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      PaginatedBatch(items: [TestItem(id: cursor.offset)], total: 1)
    }

    let load = paginator.startRefresh()
    XCTAssertTrue(paginator.isFirstLoading)
    await load.value
    XCTAssertFalse(paginator.isFirstLoading)
    XCTAssertEqual(paginator.items.count, 1)

    let cancelled = paginator.startRefresh()
    paginator.cancel()
    XCTAssertFalse(paginator.isFirstLoading)
    await cancelled.value
    XCTAssertEqual(probe.cursors.count, 1, "任务开始前已取消，不得再请求")
    XCTAssertTrue(paginator.items.isEmpty)
  }

  /// total 缺失时仍按空批次判终。
  @MainActor
  func testMissingTotalFallsBackToEmptyBatch() async {
    let probe = CursorProbe()
    let paginator = totalPaginator(probe: probe) { cursor in
      PaginatedBatch(items: cursor.page <= 2 ? [TestItem(id: cursor.page)] : [], total: nil)
    }

    await paginator.refresh()
    await paginator.loadMore()
    await paginator.loadMore()
    XCTAssertFalse(paginator.hasMore)
    XCTAssertNil(paginator.total)
    XCTAssertEqual(probe.cursors.map(\.page), [1, 2, 3])
  }

  /// 刷新时清空旧 total 与偏移，新一轮从头按新返回的 total 判终。
  @MainActor
  func testRefreshResetsTotalAndOffset() async {
    let probe = CursorProbe()
    var currentTotal = 1
    let paginator = totalPaginator(probe: probe) { cursor in
      PaginatedBatch(items: [TestItem(id: cursor.offset + 1)], total: currentTotal)
    }

    await paginator.refresh()
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(paginator.total, 1)

    currentTotal = 3
    probe.cursors.removeAll()
    await paginator.refresh()
    XCTAssertEqual(paginator.total, 3)
    XCTAssertTrue(paginator.hasMore)
    await paginator.loadMore()
    await paginator.loadMore()
    XCTAssertFalse(paginator.hasMore)
    XCTAssertEqual(paginator.items.map(\.id), [1, 2, 3])
    XCTAssertEqual(probe.cursors.map(\.offset), [0, 1, 2])
  }

  /// 每批真正并入的条目要回调一次，参数就是本批新增的那几条。
  @MainActor
  func testOnPageLoadedReceivesMergedBatchOncePerPage() async {
    var loadedBatches: [[TestItem]] = []
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { page in
        page == 1 ? [TestItem(id: 1), TestItem(id: 2)] : []
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      },
      onPageLoaded: { loadedBatches.append($0) }
    )

    await paginator.refresh()
    XCTAssertEqual(loadedBatches, [[TestItem(id: 1), TestItem(id: 2)]], "首屏并入后应回调一次")

    await paginator.loadMore()
    XCTAssertEqual(loadedBatches.count, 1, "空批次不得回调")
  }

  /// 去重后没有新内容的批次不回调：这类批次对收集方没有新信息。
  @MainActor
  func testOnPageLoadedSkipsBatchesWithoutNewContent() async {
    var loadedBatches: [[TestItem]] = []
    var seen = Set<Int>()
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in [TestItem(id: 1)] },
      processor: { items, newItems in
        let unique = newItems.filter { seen.insert($0.id).inserted }
        items.append(contentsOf: unique)
        return !unique.isEmpty
      },
      onPageLoaded: { loadedBatches.append($0) }
    )

    await paginator.refresh()
    XCTAssertEqual(loadedBatches.count, 1)

    await paginator.loadMore()
    XCTAssertEqual(loadedBatches.count, 1, "全是旧条目的批次不得回调")
  }

  /// 被取消的加载即使请求晚到返回，也不能把条目并入或回调出去。
  @MainActor
  func testOnPageLoadedDoesNotFireForCancelledLoad() async {
    let gate = AsyncGate()
    var loadedBatches: [[TestItem]] = []
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        await gate.wait()
        return [TestItem(id: 1)]
      },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      },
      onPageLoaded: { loadedBatches.append($0) }
    )

    let task = paginator.startRefresh()
    for _ in 0..<200 where !paginator.isLoading { await Task.yield() }
    XCTAssertTrue(paginator.isLoading)

    paginator.cancel()
    await gate.open()
    await task.value

    XCTAssertTrue(loadedBatches.isEmpty, "被取代的加载不得回调")
    XCTAssertTrue(paginator.items.isEmpty)
  }

  /// `preparedFirstPage` 直接走 `processor`、不经过 `loadNextPage`，这条路径不触发回调。
  /// 用它的调用方（目前是合集详情页）要自己把预备好的第一页交给收集器。
  @MainActor
  func testPreparedFirstPageDoesNotFireOnPageLoaded() async {
    var loadedBatches: [[TestItem]] = []
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in [TestItem(id: 2)] },
      processor: { items, newItems in
        items.append(contentsOf: newItems)
        return !newItems.isEmpty
      },
      preparedFirstPage: [TestItem(id: 1)],
      onPageLoaded: { loadedBatches.append($0) }
    )

    XCTAssertEqual(paginator.items, [TestItem(id: 1)])
    XCTAssertTrue(loadedBatches.isEmpty, "预置首页不触发回调")
  }

  /// 退役后所有加载与重试入口都不能再发请求，包括错误终态下的那几条。
  @MainActor
  func testRetiredPaginatorStopsEveryLoadAndRetryEntry() async {
    var fetchCount = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        fetchCount += 1
        throw TestFailure.expected
      },
      processor: { items, incoming in
        items.append(contentsOf: incoming)
        return !incoming.isEmpty
      },
      onReset: {}
    )

    await paginator.refresh()
    XCTAssertGreaterThan(fetchCount, 0, "先真的发一次请求")
    XCTAssertTrue(paginator.hasError, "失败后进入错误态")

    let countBeforeRetire = fetchCount
    paginator.retire()
    XCTAssertTrue(paginator.isRetired)

    // 这些入口在 grep 出来的实现里都最终落到 runLoadSequence，退役后必须全部无效。
    await paginator.retryAfterError()
    await paginator.loadMoreOrRetryAfterError(nil)
    await paginator.startLoadMoreOrRetryAfterError(nil).value
    await paginator.startRetryAfterError().value
    await paginator.refresh()
    await paginator.loadMore(nil)

    XCTAssertEqual(fetchCount, countBeforeRetire, "退役后任何入口都不能再发请求")
  }

  /// 退役后的重试入口不能把已经判终的加载状态改回可以继续加载。
  @MainActor
  func testRetiredPaginatorDoesNotReopenLoadingAfterRetryEntries() async {
    var fetchCount = 0
    let paginator = Paginator<TestItem>(
      apiService: fixtureClient,
      threshold: 1,
      fetcher: { _ in
        fetchCount += 1
        throw TestFailure.expected
      },
      processor: { items, incoming in
        items.append(contentsOf: incoming)
        return !incoming.isEmpty
      },
      onReset: {}
    )

    await paginator.refresh()
    // 连续失败到上限后 `hasMore` 变 false；此后再重试，若没拦退役就会把它改回 true。
    while paginator.hasMore && fetchCount < 10 {
      await paginator.loadMore(nil)
    }
    XCTAssertFalse(paginator.hasMore, "连续失败后应停止后续加载")
    XCTAssertTrue(paginator.hasError, "仍处于错误态")

    let hasMoreBeforeRetire = paginator.hasMore
    let countBeforeRetire = fetchCount
    paginator.retire()

    await paginator.retryAfterError()
    XCTAssertEqual(paginator.hasMore, hasMoreBeforeRetire, "退役后重试不能把 hasMore 改回 true")

    await paginator.loadMoreOrRetryAfterError(nil)
    XCTAssertEqual(paginator.hasMore, hasMoreBeforeRetire, "退役后触底重试同样不能改写加载状态")
    XCTAssertEqual(fetchCount, countBeforeRetire, "退役后不能发请求")
  }
}

@MainActor
private final class CursorProbe {
  var backgroundRequests: [Bool] = []
  var cursors: [PageCursor] = []
}
