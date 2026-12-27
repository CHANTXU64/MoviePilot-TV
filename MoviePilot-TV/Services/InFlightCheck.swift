import Foundation

/// 同一个 key 的在途检查只发一次请求：后到的调用者等待同一结果。
///
/// 这样设置页重建时既不会拿旧缓存干等，也不会重复请求或让旧结果覆盖新结果。
@MainActor
final class InFlightCheck<Value: Sendable> {
  nonisolated deinit {}

  private var tasks: [String: Task<Value, Never>] = [:]

  func run(_ key: String, operation: @escaping @MainActor () async -> Value) async -> Value {
    if let task = tasks[key] {
      return await task.value
    }
    let task = Task { @MainActor in
      defer { tasks.removeValue(forKey: key) }
      return await operation()
    }
    tasks[key] = task
    return await task.value
  }
}
