import Foundation
import SwiftUI
import Combine

@MainActor
class StatusViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var statistic: Statistic?
  @Published var storage: Storage?
  @Published var downloader: DownloaderInfo?
  @Published private(set) var hasCompletedInitialLoad = false
  @Published private(set) var refreshFailureReason: String?

  private let apiService: APIService

  init(apiService: APIService) {
    self.apiService = apiService
  }

  var accessPolicy: AccessPolicy { apiService.accessPolicy }

  var canRequestSuperUserEndpoints: Bool {
    apiService.canRequestSuperUserEndpoints
  }

  var unavailableValueText: String {
    hasCompletedInitialLoad ? "未获取" : "正在获取…"
  }

  // 页面可以保留上次完整快照。强刷期间或失败后，轮询只认重新核实的值。
  private func readMetric<Value: Sendable>(
    _ cache: CoalescingCache<String, Value>, key: String, isPolling: Bool,
    load: @escaping @MainActor () async throws -> Value
  ) async throws -> Value {
    try await apiService.sessionCachedValue(
      cache, key: key, forceRefresh: !isPolling,
      acceptsCachedValue: { _ in !cache.isRefreshFallback(for: key) }, load: load)
  }

  func refreshAllData(isPolling: Bool = false) async {
    guard apiService.canRequestSuperUserEndpoints else {
      statistic = nil
      storage = nil
      downloader = nil
      refreshFailureReason = nil
      hasCompletedInitialLoad = true
      return
    }

    let sessionSnapshot = apiService.sessionSnapshot()
    // 刷新统计信息
    do {
      let reads = apiService.sessionScope.reads
      async let stat = readMetric(reads.statistics, key: "counts", isPolling: isPolling) {
        try await self.apiService.fetchStatistic()
      }
      async let stor = readMetric(reads.space, key: "space", isPolling: isPolling) {
        try await self.apiService.fetchStorage()
      }
      async let down = apiService.fetchDownloaderInfo()

      let values = try await (stat, stor, down)
      guard !Task.isCancelled,
        apiService.isSessionUnchanged(from: sessionSnapshot),
        apiService.canRequestSuperUserEndpoints
      else { return }
      statistic = values.0
      storage = values.1
      downloader = values.2
      refreshFailureReason = nil
      hasCompletedInitialLoad = true
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled,
        apiService.isSessionUnchanged(from: sessionSnapshot),
        apiService.canRequestSuperUserEndpoints
      else { return }
      hasCompletedInitialLoad = true
      refreshFailureReason = APIError.readFailureReason(error, retry: "正在自动重试")
        ?? "更新失败，正在自动重试"
      Logger.error("Error fetching dashboard data: \(error)")
    }
  }
}
