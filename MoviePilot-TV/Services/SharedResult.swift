import Foundation

/// 多个调用者等待同一次任务。取消只移除自己的等待，任务的生命周期由持有者控制。
@MainActor
final class SharedResult<Value: Sendable> {
  nonisolated deinit {}

  private(set) var result: Result<Value, Error>?
  private var waiters: [UUID: CheckedContinuation<Result<Value, Error>, Never>] = [:]

  #if TESTING
    var waiterCount: Int { waiters.count }
  #endif

  private func addWaiter(
    _ id: UUID,
    _ continuation: CheckedContinuation<Result<Value, Error>, Never>
  ) {
    if let result {
      continuation.resume(returning: result)
    } else {
      waiters[id] = continuation
    }
  }

  /// 完成与取消都在 MainActor 上从 `waiters` 取走续体后再恢复，保证每个等待者只恢复一次。
  private func cancelWaiter(_ id: UUID) {
    waiters.removeValue(forKey: id)?.resume(returning: .failure(CancellationError()))
  }

  func complete(with result: Result<Value, Error>) {
    self.result = result
    let pendingWaiters = waiters.values
    waiters.removeAll()
    for waiter in pendingWaiters {
      waiter.resume(returning: result)
    }
  }

  func wait() async throws -> Result<Value, Error> {
    try Task.checkCancellation()
    if let result { return result }
    let waiterID = UUID()
    let result = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        self.addWaiter(waiterID, continuation)
      }
    } onCancel: {
      Task { @MainActor in
        self.cancelWaiter(waiterID)
      }
    }
    try Task.checkCancellation()
    return result
  }
}

/// 由持有者管理一次共享请求。请求完成时清理在途记录，单个调用者可以提前离开。
@MainActor
final class SharedAttempt<Value: Sendable> {
  nonisolated deinit {}
  let id = UUID()
  let completion = SharedResult<Value>()
  let task: Task<Void, Never>

  init(_ perform: @escaping @MainActor (UUID) async throws -> Value) {
    task = Task { [completion, id] in
      do {
        try Task.checkCancellation()
        let value = try await perform(id)
        completion.complete(with: .success(value))
      } catch {
        completion.complete(with: .failure(error))
      }
    }
  }

  func value() async throws -> Value { try await completion.wait().get() }
}
