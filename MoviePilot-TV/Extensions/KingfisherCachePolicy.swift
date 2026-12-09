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

enum KingfisherCachePolicy {
  static let memoryExpirationSeconds: TimeInterval = 300

  /// 磁盘缓存固定 2GB：热数据只有几十 MB，32GB 机型的稳态 1–2GB 也可接受；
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

  /// Kingfisher 会在进入后台或终止时自动清理；tvOS 上这两个时机是否总会到达不确定。
  /// 这里冷启动按天节流兜底一次，之后前台每 2 小时清理一次，覆盖长时间驻留的情况。
  static func startDiskCacheMaintenance() {
    guard NSClassFromString("XCTestCase") == nil else { return }
    Task { @MainActor in
      do {
        try await Task.sleep(for: launchCleanupDelay)
      } catch {
        return
      }
      let schedule = DiskCacheCleanupSchedule(key: cleanupScheduleKey)
      if schedule.isDue(defaults: .standard, now: Date()) {
        await runDiskCacheCleanup(schedule)
      }
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: cleanupInterval)
        } catch {
          break
        }
        await runDiskCacheCleanup(schedule)
      }
    }
  }

  private static func runDiskCacheCleanup(_ schedule: DiskCacheCleanupSchedule) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      cleanDiskCache(in: KingfisherManager.shared.cache) {
        continuation.resume()
      }
    }
    schedule.record(in: .standard, at: Date())
  }

  /// 清理入口单独暴露，便于用例用命名 cache 验证真实裁剪行为。
  static func cleanDiskCache(
    in cache: ImageCache = KingfisherManager.shared.cache,
    completion: (@Sendable () -> Void)? = nil
  ) {
    cache.cleanExpiredDiskCache(completion: completion)
  }
}
