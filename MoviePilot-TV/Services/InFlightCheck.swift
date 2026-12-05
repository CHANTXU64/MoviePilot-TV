import Foundation

/// 同一个 key 的在途检查只发一次请求：后到的调用者等待同一结果。
///
/// 这样设置页重建时既不会拿旧缓存干等，也不会重复请求或让旧结果覆盖新结果。
@MainActor
final class InFlightCheck<Value: Sendable> {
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

/// 按上次结果选择检查间隔。记录和节流跨页面及 App 重启保留。
nonisolated struct VersionCheckSchedule {
  static let regularInterval: TimeInterval = 12 * 60 * 60
  static let retryInterval: TimeInterval = 60 * 60

  let key: String

  func shouldCheck(defaults: UserDefaults, now: Date) -> Bool {
    guard let record = defaults.dictionary(forKey: key),
      let checkedAt = record["checkedAt"] as? Date,
      let completed = record["succeeded"] as? Bool
    else { return true }
    let elapsed = now.timeIntervalSince(checkedAt)
    let interval = completed ? Self.regularInterval : Self.retryInterval
    return elapsed < 0 || elapsed >= interval
  }

  func record(in defaults: UserDefaults, at date: Date, completed: Bool) {
    defaults.set(["checkedAt": date, "succeeded": completed], forKey: key)
  }
}
