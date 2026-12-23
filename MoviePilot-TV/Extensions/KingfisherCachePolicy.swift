import Foundation
import Kingfisher

/// 磁盘缓存的每日清理节流。记录与判断可注入，便于测试。
nonisolated struct DiskCacheCleanupSchedule {
  static let interval: TimeInterval = 24 * 60 * 60

  let key: String

  func isDue(defaults: UserDefaults, now: Date) -> Bool {
    guard let last = defaults.object(forKey: key) as? Date else { return true }
    let elapsed = now.timeIntervalSince(last)
    return elapsed < 0 || elapsed >= Self.interval
  }

  func record(in defaults: UserDefaults, at date: Date) {
    defaults.set(date, forKey: key)
  }
}

/// 防止维护任务被取消、Kingfisher 仍在清理时，下一次前台又发起重复扫盘。
@MainActor
final class DiskCacheCleanupGate {
  nonisolated deinit {}

  private(set) var isCleaning = false

  /// 已有清理在进行时直接跳过；返回是否真的执行了操作。
  @discardableResult
  func run(_ operation: () async -> Void) async -> Bool {
    guard !isCleaning else { return false }
    isCleaning = true
    defer { isCleaning = false }
    await operation()
    return true
  }

  static let shared = DiskCacheCleanupGate()
}

/// 磁盘缓存维护循环。依赖全部可注入，便于覆盖调度路径。
@MainActor
struct DiskCacheMaintenanceRunner {
  let schedule: DiskCacheCleanupSchedule
  let defaults: UserDefaults
  let gate: DiskCacheCleanupGate
  let now: () -> Date
  let sleep: (Duration) async throws -> Void
  let clean: () async -> Void

  init(
    schedule: DiskCacheCleanupSchedule = .init(key: KingfisherCachePolicy.cleanupScheduleKey),
    defaults: UserDefaults = .standard,
    gate: DiskCacheCleanupGate = .shared,
    now: @escaping () -> Date = Date.init,
    sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    clean: @escaping () async -> Void = { await ImageCache.default.cleanExpiredDiskCache() }
  ) {
    self.schedule = schedule
    self.defaults = defaults
    self.gate = gate
    self.now = now
    self.sleep = sleep
    self.clean = clean
  }

  /// 每次进入前台：先等首屏稳定，按天决定是否做一次兜底清理，然后每 2 小时清理一次。
  /// 离开前台时由调用方取消，下次回来重新计时，避免挂起回来后立刻扫盘。
  func run() async {
    do {
      try await sleep(KingfisherCachePolicy.launchCleanupDelay)
    } catch {
      return
    }
    if schedule.isDue(defaults: defaults, now: now()) {
      await cleanAndRecord()
    }
    while !Task.isCancelled {
      do {
        try await sleep(KingfisherCachePolicy.cleanupInterval)
      } catch {
        break
      }
      await cleanAndRecord()
    }
  }

  /// Kingfisher 的清理回调不区分成功失败，这里记录的是最近一次清理完成时间；
  /// 失败重试依赖同进程的下一次周期清理，或下一次冷启动的每日兜底。
  /// 已有清理在进行时直接跳过，避免任务取消后重复扫盘。
  private func cleanAndRecord() async {
    guard !Task.isCancelled else { return }
    guard await gate.run(clean) else { return }
    schedule.record(in: defaults, at: now())
  }
}

enum KingfisherCachePolicy {
  static let memoryExpirationSeconds: TimeInterval = 300

  /// 磁盘缓存的清理触发阈值：达到 2GB 后由维护循环按 LRU 裁到约 1GB。
  /// Kingfisher 写入时不会检查这个值，两次清理之间没有硬上限；
  /// 不读取机身容量，避免使用 Required Reason 的磁盘空间 API。
  static let diskSizeLimitBytes = 2 * 1024 * 1024 * 1024

  static let cleanupScheduleKey = "kingfisherDiskCacheLastCleanupAt"
  /// 延后到首屏之后清理，避免和图片磁盘读抢同一个串行队列。
  static let launchCleanupDelay: Duration = .seconds(8)
  /// 前台驻留时每 2 小时兜底清理一次，避免长时间浏览把磁盘写超上限。
  static let cleanupInterval: Duration = .seconds(2 * 60 * 60)

  static func apply(memoryOptimizationEnabled: Bool, to cache: ImageCache = .default) {
    var config = cache.memoryStorage.config
    config.totalCostLimit = (memoryOptimizationEnabled ? 250 : 300) * 1024 * 1024
    config.expiration = .seconds(memoryExpirationSeconds)
    cache.memoryStorage.config = config

    var diskConfig = cache.diskStorage.config
    diskConfig.sizeLimit = UInt(diskSizeLimitBytes)
    cache.diskStorage.config = diskConfig
  }

  /// 由根视图绑定 `scenePhase == .active` 调用；测试宿主不跑真实维护循环。
  static func runDiskCacheMaintenance() async {
    guard NSClassFromString("XCTestCase") == nil else { return }
    let runner = DiskCacheMaintenanceRunner()
    await runner.run()
  }
}
