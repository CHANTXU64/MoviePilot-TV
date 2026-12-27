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

  func refreshAllData() async {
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
      async let stat = apiService.fetchStatistic()
      async let stor = apiService.fetchStorage()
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
