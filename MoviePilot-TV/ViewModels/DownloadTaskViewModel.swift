import Combine
import Foundation
import SwiftUI

@MainActor
class DownloadTaskViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var clients: [DownloaderConf] = []
  @Published var selectedClient: String = ""
  @Published var downloads: [DownloadingInfo] = []
  @Published private(set) var loadedClient: String = ""
  @Published private(set) var clientsLoadError: String?
  var clientsLoadFailed: Bool { clientsLoadError != nil }
  /// 第一次结果之前任务列表请求失败的下载器。绑定下载器：切到别的下载器后不沿用失败文字。
  @Published private var downloadsLoadFailure: (client: String, message: String)?
  var downloadsLoadFailedClient: String? { downloadsLoadFailure?.client }
  var downloadsLoadError: String? {
    downloadsLoadFailedClient == selectedClient ? downloadsLoadFailure?.message : nil
  }
  /// `/download/` 返回 403：当前账号没有下载管理权限。保留区块，只显示权限提示并停止重试。
  @Published private(set) var downloadsPermissionDenied = false
  @Published var errorMessage: String?

  @Published private(set) var downloadScopeNotice: String?

  private static func scopeNotice(for apiService: APIService) -> String? {
    guard apiService.backendVersion.lastConfirmedForCredential == nil, apiService.accessPolicy.downloads == .own else { return nil }
    return "服务器版本待核实，暂时仅显示当前账号的下载任务。"
  }

  var canOperateDownloads: Bool {
    !loadedClient.isEmpty && loadedClient == selectedClient
  }

  private let apiService: APIService
  private var versionObservation: AnyCancellable?
  private var downloadLoadGeneration = 0
  private var presentationGeneration = 0
  private var isPresentationActive = true
  private var hasLoadedClients = false
  private var consecutiveClientsFailures = 0
  private var consecutiveDownloadsFailures = 0

  private static let pollingFailureNotificationThreshold = 5

  init(apiService: APIService) {
    self.apiService = apiService
    downloadScopeNotice = Self.scopeNotice(for: apiService)
    var previous = apiService.accessPolicy
    versionObservation = apiService.backendVersionChanges.sink { [weak self] _ in
      guard let self else { return }
      let policy = self.apiService.accessPolicy
      let notice = Self.scopeNotice(for: self.apiService)
      if downloadScopeNotice != notice { downloadScopeNotice = notice }
      defer { previous = policy }
      guard previous.downloads != policy.downloads
        || previous.supportsDownloadPermissionState != policy.supportsDownloadPermissionState else { return }
      downloadLoadGeneration += 1
      downloads = []
      loadedClient = ""
      downloadsPermissionDenied = false
      downloadsLoadFailure = nil
      if isPresentationActive && hasLoadedClients && self.apiService.session.ownership.credentialRejected != true {
        Task { [weak self] in await self?.loadDownloads() }
      }
    }
  }

  /// 当前选中的下载器还没拿到任务列表时（首次进入或刚切换下载器），列表区域显示什么。
  /// 拿到后为 nil，按实际列表显示；下载器列表失败、没有下载器或无权限时也为 nil，沿用各自原有的文字。
  enum PendingLoadState: Equatable {
    /// 还在等这个下载器的第一次结果：转圈，不能先说「暂无下载任务」，也不显示上一个下载器的任务。
    case loading
    /// 这个下载器在拿到结果前请求失败：轮询继续自动重试，同时一直显示失败文字。
    case failed
  }

  var pendingLoadState: PendingLoadState? {
    guard apiService.accessPolicy.canManageDownloads, !clientsLoadFailed, !downloadsPermissionDenied else {
      return nil
    }
    if hasLoadedClients && selectedClient.isEmpty { return nil }
    guard !canOperateDownloads else { return nil }
    return downloadsLoadFailedClient == selectedClient ? .failed : .loading
  }

  /// 主 Tab 生命周期门禁。generation 让“切走后又快速切回”的旧独立 Task 也无法写回。
  func setPresentationActive(_ isActive: Bool) {
    guard isPresentationActive != isActive else { return }
    isPresentationActive = isActive
    if isActive {
      // 重新进入状态页时再试一次；管理员可能已经补开下载管理权限。
      downloadsPermissionDenied = false
    }
    presentationGeneration &+= 1
    downloadLoadGeneration &+= 1
  }

  func initialLoad() async {
    let currentPresentationGeneration = presentationGeneration
    guard isPresentationActive, !Task.isCancelled else { return }
    guard apiService.accessPolicy.canManageDownloads else {
      clearForRestrictedUser()
      return
    }
    let sessionSnapshot = apiService.sessionSnapshot()
    await loadClientsIfNeeded()
    guard isPresentationActive,
      currentPresentationGeneration == presentationGeneration,
      !Task.isCancelled,
      apiService.isSessionUnchanged(from: sessionSnapshot)
    else { return }
    await loadDownloads()
  }

  func loadClientsIfNeeded() async {
    let currentPresentationGeneration = presentationGeneration
    guard isPresentationActive, !Task.isCancelled, !hasLoadedClients else { return }
    let sessionSnapshot = apiService.sessionSnapshot()
    do {
      let loadedClients = try await apiService.fetchDownloadClients()
      guard isPresentationActive,
        currentPresentationGeneration == presentationGeneration,
        !Task.isCancelled,
        apiService.isSessionUnchanged(from: sessionSnapshot)
      else { return }
      hasLoadedClients = true
      clientsLoadError = nil
      consecutiveClientsFailures = 0
      clients = loadedClients
      if let first = loadedClients.first(where: { $0.enabled?.value ?? false })
        ?? loadedClients.first
      {
        selectedClient = first.name
      }
    } catch is CancellationError {
      return
    } catch {
      guard isPresentationActive,
        currentPresentationGeneration == presentationGeneration,
        !Task.isCancelled
      else { return }
      let message = APIError.readFailureReason(error, retry: "正在自动重试") ?? "下载器列表加载失败，正在自动重试。"
      clientsLoadError = message
      consecutiveClientsFailures += 1
      reportPollingFailureIfNeeded(
        &consecutiveClientsFailures,
        message: message
      )
      Logger.error("Error fetching clients: \(error)")
    }
  }

  func loadDownloads() async {
    let currentPresentationGeneration = presentationGeneration
    guard isPresentationActive, !Task.isCancelled else { return }
    guard apiService.accessPolicy.canManageDownloads else {
      clearForRestrictedUser()
      return
    }
    guard !downloadsPermissionDenied else { return }
    await loadClientsIfNeeded()
    guard isPresentationActive,
      currentPresentationGeneration == presentationGeneration,
      !Task.isCancelled
    else { return }
    downloadLoadGeneration += 1
    let currentGeneration = downloadLoadGeneration
    let clientName = selectedClient
    guard !clientName.isEmpty else { return }
    do {
      var newDownloads = try await apiService.fetchDownloading(clientName: clientName)
      guard isPresentationActive,
        currentPresentationGeneration == presentationGeneration,
        !Task.isCancelled,
        selectedClient == clientName,
        currentGeneration == downloadLoadGeneration
      else {
        return
      }

      let policy = apiService.accessPolicy
      newDownloads = newDownloads.filter { policy.canViewDownload(userid: $0.userid, username: $0.username) }

      let newDownloadIds = Set(newDownloads.map { $0.id })
      let existingDownloadsById = Dictionary(uniqueKeysWithValues: downloads.map { ($0.id, $0) })

      // 1. 更新现有下载项（通过对象自身的 @Published 属性，不直接修改数组）
      for newDownload in newDownloads {
        existingDownloadsById[newDownload.id]?.update(with: newDownload)
      }

      // 2. 仅在有项目添加或删除时才修改数组
      let hasRemovals = downloads.contains { !newDownloadIds.contains($0.id) }
      let newItems = newDownloads.filter { existingDownloadsById[$0.id] == nil }

      if hasRemovals || !newItems.isEmpty {
        downloads.removeAll { !newDownloadIds.contains($0.id) }
        for newDownload in newItems.reversed() {
          downloads.insert(newDownload, at: 0)
        }
      }
      if loadedClient != clientName {
        loadedClient = clientName
      }
      downloadsLoadFailure = nil
      consecutiveDownloadsFailures = 0
    } catch is CancellationError {
      return
    } catch {
      if apiService.accessPolicy.supportsDownloadPermissionState, Self.isDownloadPermissionDenied(error) {
        guard isPresentationActive,
          currentPresentationGeneration == presentationGeneration,
          !Task.isCancelled,
          selectedClient == clientName,
          currentGeneration == downloadLoadGeneration
        else { return }
        downloadsPermissionDenied = true
        downloadLoadGeneration += 1
        downloadsLoadFailure = nil
        consecutiveDownloadsFailures = 0
        downloads = []
        loadedClient = ""
        return
      }
      // 和成功路径同一套校验：切换下载器或有更新的请求后，旧请求的失败既不显示到当前下载器上，
      // 也不计入连续失败次数。
      guard isPresentationActive,
        currentPresentationGeneration == presentationGeneration,
        !Task.isCancelled,
        selectedClient == clientName,
        currentGeneration == downloadLoadGeneration
      else { return }
      let message = APIError.readFailureReason(error, retry: "正在自动重试") ?? "下载任务刷新失败，正在自动重试。"
      downloadsLoadFailure = (clientName, message)
      consecutiveDownloadsFailures += 1
      reportPollingFailureIfNeeded(
        &consecutiveDownloadsFailures,
        message: message
      )
      Logger.error("Error loading downloads: \(error)")
    }
  }

  private func clearForRestrictedUser() {
    downloadLoadGeneration += 1
    hasLoadedClients = false
    clientsLoadError = nil
    downloadsPermissionDenied = false
    downloadsLoadFailure = nil
    clients = []
    selectedClient = ""
    downloads = []
    loadedClient = ""
  }

  private static func isDownloadPermissionDenied(_ error: Error) -> Bool {
    guard let apiError = error as? APIError else { return false }
    switch apiError {
    case .confirmedForbidden(let statusCode, let message):
      // `/user/current` 成功只证明 token 仍有效；反代/WAF 也可能单独拦截 `/download/`。
      // 只有 MoviePilot 下载接口的官方拒绝文案才能进入权限提示。
      guard statusCode == 403, let message else { return false }
      return message.trimmingCharacters(in: .whitespacesAndNewlines) == "用户权限不足"
    default:
      return false
    }
  }

  private func reportPollingFailureIfNeeded(
    _ consecutiveFailures: inout Int,
    message: String
  ) {
    guard consecutiveFailures > Self.pollingFailureNotificationThreshold else { return }
    consecutiveFailures = 0
    errorMessage = message
  }

  func settingsTarget(for item: DownloadingInfo, clientName: String) -> DownloadTaskTarget? {
    guard isPresentationActive, canOperateDownloads, loadedClient == clientName,
      apiService.accessPolicy.canManageDownloads, downloads.contains(where: { $0 === item }),
      let client = clients.first(where: { $0.name == clientName }) else { return nil }
    return DownloadTaskTarget(client: client, item: item, version: apiService.backendVersion)
  }

  private func performDownloadAction(
    clientName: String, hash: String,
    _ action: (String, String) async throws -> (success: Bool, message: String?)
  ) async throws -> (success: Bool, message: String?) {
    let presentation = presentationGeneration
    return try await apiService.withVerifiedMutation(requiring: .downloadScope) {
      guard isPresentationActive, presentation == presentationGeneration,
        canOperateDownloads, loadedClient == clientName, downloads.contains(where: { $0.hash == hash })
      else { throw CancellationError() }
      return try await action(clientName, hash)
    }
  }

  func stopDownload(clientName: String, hash: String) async -> Bool {
    guard apiService.accessPolicy.canManageDownloads else { return false }
    guard canOperateDownloads, loadedClient == clientName else { return false }
    do {
      let (success, message) = try await performDownloadAction(
        clientName: clientName, hash: hash, apiService.stopDownload)
      guard canOperateDownloads, loadedClient == clientName else { return false }
      if !success {
        errorMessage = message ?? "暂停下载失败，请稍后重试。"
        Logger.error("Failed to stop download: \(message ?? "Unknown error")")
      }
      return success
    } catch is CancellationError {
      return false
    } catch {
      errorMessage = APIError.failureText(error, fallback: "暂停下载失败，请稍后重试。")
      Logger.error("Error stopping download: \(error)")
      return false
    }
  }

  func startDownload(clientName: String, hash: String) async -> Bool {
    guard apiService.accessPolicy.canManageDownloads else { return false }
    guard canOperateDownloads, loadedClient == clientName else { return false }
    do {
      let (success, message) = try await performDownloadAction(
        clientName: clientName, hash: hash, apiService.startDownload)
      guard canOperateDownloads, loadedClient == clientName else { return false }
      if !success {
        errorMessage = message ?? "启动下载失败，请稍后重试。"
        Logger.error("Failed to start download: \(message ?? "Unknown error")")
      }
      return success
    } catch is CancellationError {
      return false
    } catch {
      errorMessage = APIError.failureText(error, fallback: "启动下载失败，请稍后重试。")
      Logger.error("Error starting download: \(error)")
      return false
    }
  }

  @MainActor
  func deleteDownload(clientName: String, hash: String) async {
    guard apiService.accessPolicy.canManageDownloads else { return }
    guard canOperateDownloads, loadedClient == clientName else { return }
    // 发起删除时的会话的试看服务：换了账号后旧服务已拆除，不会把删除记到新账号上。
    let trials = apiService.sessionScope.episodeTrial
    do {
      let (success, message) = try await performDownloadAction(
        clientName: clientName, hash: hash, apiService.deleteDownload)
      // 正在试看的下载被删了：试看马上结束，不用等它查不到下载的期限。
      // 删除已经生效，等回执期间切到别的下载器也要通知；当前下载器只决定要不要改屏幕上的列表。
      if success { Task { await trials.downloadTaskDeleted(hash: hash, downloader: clientName) } }
      guard canOperateDownloads, loadedClient == clientName else { return }

      if success {
        downloads.removeAll { $0.hash == hash }
      } else {
        errorMessage = message ?? "删除下载失败，请稍后重试。"
        Logger.error("Failed to delete download: \(message ?? "Unknown error")")
      }
    } catch is CancellationError {
      return
    } catch {
      errorMessage = APIError.failureText(error, fallback: "删除下载失败，请稍后重试。")
      Logger.error("Error deleting download: \(error)")
    }
  }
}
