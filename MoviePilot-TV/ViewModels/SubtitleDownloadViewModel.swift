import Combine
import Foundation

@MainActor
final class SubtitleDownloadViewModel: ObservableObject, Identifiable {
  let id = UUID()
  struct Target: Equatable {
    let identity: MediaIdentity
    let savePath: String?
  }
  enum State: Equatable {
    case editing, submitting(Target), completed, failed(String), invalidated, closed
  }

  /// 只有字幕下载接口返回业务结果才算服务端处理结束。代理 502/503/504、取消、超时和断线都还可能继续落盘。
  enum RemoteExchange: Equatable {
    case pending
    case serverFinished
    case interrupted
  }

  let subtitle: SubtitleInfo
  @Published private(set) var state: State = .editing
  @Published private(set) var remoteExchange: RemoteExchange = .pending
  /// 服务端写下的字幕文件路径（`/download/subtitle` 的 `data.files`）；旧版没有这个字段时为空。
  /// 成功提示里用它写明存到了哪里。
  @Published private(set) var savedFiles: [String] = []
  @Published private(set) var mediaSource: MediaSearchSource
  @Published var mediaId: String
  @Published private(set) var selectedSavePath: String?
  @Published private(set) var directories: [DownloadDirectory] = []
  @Published private(set) var directoryError: String?
  @Published private(set) var isLoadingDirectories = false

  private let onDownloaded: (String?) -> Void
  private let apiService: APIService
  private let session: APIServiceSessionSnapshot
  private var downloadTask: Task<Void, Never>?
  private var sessionSubscription: AnyCancellable?

  init(
    subtitle: SubtitleInfo, request: SubtitleSearchRequest,
    apiService: APIService = .shared, session: APIServiceSessionSnapshot? = nil,
    bindsCurrentMedia: Bool = true,
    onDownloaded: @escaping (String?) -> Void = { _ in }
  ) {
    self.subtitle = subtitle
    self.onDownloaded = onDownloaded
    self.apiService = apiService
    self.session = session ?? apiService.sessionSnapshot()
    // 预填身份的来源与 ID 成对使用；来源无法识别时不把 ID 挪到别的来源下。
    // 未完成匹配的候选不绑定当前媒体，避免把字幕下进尚未对上的片子。
    let identity = bindsCurrentMedia ? request.initialMediaIdentity : nil
    let initialSource = identity.flatMap { MediaSearchSource(rawValue: $0.source) }
    mediaSource = initialSource
      ?? MediaSearchSource(rawValue: apiService.settings?.RECOGNIZE_SOURCE ?? "") ?? .themoviedb
    mediaId = initialSource == nil ? "" : identity?.mediaId ?? ""
    sessionSubscription = apiService.sessionInvalidationPublisher(for: self.session).sink { [weak self] in
      guard let self, self.state != .closed, self.state != .completed else { return }
      self.state = .invalidated
      self.downloadTask?.cancel()
    }
  }

  nonisolated deinit { downloadTask?.cancel() }

  private var isSessionValid: Bool {
    apiService.isSessionUnchanged(from: session) && apiService.canAccess(.search)
  }
  var canEdit: Bool {
    guard isSessionValid else { return false }
    return switch state {
    case .editing, .failed: true
    default: false
    }
  }
  var isSubmitting: Bool {
    if case .submitting = state { return true }
    return false
  }
  static let invalidatedMessage = "登录状态已更新，请关闭后重新搜索字幕。"
  static let noSearchPermissionMessage = "当前账号没有搜索权限，无法下载字幕。"

  /// 登录已变或没有了搜索权限：这个面板只能关掉。设置都不可用，主按钮变成「关闭」。
  var mustClose: Bool {
    switch state {
    case .invalidated: true
    case .editing, .failed: !isSessionValid
    default: false
    }
  }

  /// 面板上优先显示的原因：只能关掉时说明是登录变了还是没有权限，其次是下载失败。
  var failure: String? {
    if mustClose {
      return apiService.isSessionUnchanged(from: session)
        ? Self.noSearchPermissionMessage : Self.invalidatedMessage
    }
    if case .failed(let message) = state { return message }
    return nil
  }
  private var normalizedMediaId: String {
    mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  /// 字幕必须对应到一部媒体才能下载；还没有媒体 ID 时提示怎么填。
  static let missingMediaIdMessage = "请填写字幕对应的媒体 ID，可点击放大镜按名称查询。"

  /// 面板上显示的提示：下载失败或登录失效优先；其次是保存路径加载失败（能编辑时才有意义，可重试）；
  /// 最后是媒体 ID 还没填好。和 `canSubmit` 用同一套判断，按钮不可用时一定有原因可看。
  var statusMessage: String? {
    if let failure { return failure }
    guard canEdit else { return nil }
    if let directoryError { return directoryError }
    if normalizedMediaId.isEmpty { return Self.missingMediaIdMessage }
    return mediaSource.isValidManualId(normalizedMediaId)
      ? nil : MediaSearchSource.invalidManualIdMessage
  }

  /// 显示的是保存路径加载失败时，「重试」重新加载目录。
  var canRetryDirectories: Bool {
    failure == nil && canEdit && directoryError != nil
  }

  /// 下载成功后给用户看的提示：字幕存到了哪里，以及怎么让它出现在播放器里。只有 `.completed` 时有值。
  /// MoviePilot 把字幕存进下载目录、用站点原名，媒体服务器按文件名对不上，播放时看不到，所以要说清楚这一步。
  var completionMessage: String? {
    guard case .completed = state else { return nil }
    var lines: [String] = []
    if savedFiles.isEmpty {
      lines.append("字幕已下载，保存在 MoviePilot 的下载目录里。")
    } else {
      lines.append("字幕已下载到 MoviePilot 的下载目录：")
      lines.append(contentsOf: savedFiles.prefix(Self.completionFileLimit))
      if savedFiles.count > Self.completionFileLimit {
        lines.append("等 \(savedFiles.count) 个文件")
      }
    }
    lines.append("要在 MoviePilot 里整理，或把字幕文件改名后放到视频旁边，播放时才会显示。")
    return lines.joined(separator: "\n")
  }

  /// 提示里最多列一条路径：面板只放得下几行，剩下的用「等 N 个文件」带过，保证最后那句说明不被截掉。
  private static let completionFileLimit = 1

  var canSubmit: Bool {
    canEdit && !normalizedMediaId.isEmpty && mediaSource.isValidManualId(normalizedMediaId)
  }

  var savePathChoices: [String] {
    var seen = Set<String>()
    return directories.compactMap { directory in
      guard let path = directory.save_path,
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        seen.insert(path).inserted else { return nil }
      return path
    }
  }

  func selectSource(_ source: MediaSearchSource) {
    guard canEdit, source != mediaSource else { return }
    mediaSource = source
    mediaId = ""
  }

  func selectSavePath(_ path: String?) {
    guard canEdit else { return }
    selectedSavePath = path
  }

  func loadDirectories() async {
    guard canEdit, !isLoadingDirectories else { return }
    isLoadingDirectories = true
    directoryError = nil
    defer { isLoadingDirectories = false }
    do {
      let directories = try await apiService.fetchDownloadDirectories()
      guard state != .closed, isSessionValid, !Task.isCancelled else { return }
      self.directories = directories
      directoryError = nil
    } catch is CancellationError {
      return
    } catch {
      guard state != .closed, isSessionValid, !Task.isCancelled else { return }
      directoryError = error.localizedDescription
    }
  }

  @discardableResult
  func submit() -> Task<Void, Never>? {
    guard canSubmit else { return nil }
    let target = Target(
      identity: MediaIdentity(source: mediaSource.rawValue, mediaId: normalizedMediaId),
      savePath: selectedSavePath
    )
    state = .submitting(target)
    // 重试必须从 pending 重新计，否则取消和断线会沿用上一次的已结束状态。
    remoteExchange = .pending
    savedFiles = []
    let task = Task { [weak self, apiService, session, subtitle] in
      defer { self?.downloadTask = nil }
      do {
        let files = try await apiService.downloadSubtitle(
          subtitle: subtitle, mediaSource: target.identity.source,
          mediaId: target.identity.mediaId, savePath: target.savePath
        )
        // 正常返回说明同步下载接口已经结束。先记下这个事实，再决定能否把成功显示出来。
        guard let self else { return }
        self.remoteExchange = .serverFinished
        guard apiService.isSessionUnchanged(from: session),
          self.state == .submitting(target) else { return }
        // 超时会直接取消任务。响应已经回来也不能把已取消的下载显示成成功。
        guard !Task.isCancelled else {
          self.state = .failed(Self.interruptedDownloadMessage)
          return
        }
        self.savedFiles = files
        self.onDownloaded(subtitle.enclosure)
        self.state = .completed
      } catch {
        guard let self else { return }
        if Self.serverFinished(error) {
          self.remoteExchange = .serverFinished
        } else if self.remoteExchange == .pending {
          self.remoteExchange = .interrupted
        }
        guard self.state == .submitting(target) else { return }
        if error is CancellationError || Task.isCancelled {
          self.state = .failed(Self.interruptedDownloadMessage)
        } else {
          self.state = .failed(error.localizedDescription)
        }
      }
    }
    downloadTask = task
    return task
  }

  func close() {
    if remoteExchange == .pending {
      remoteExchange = .interrupted
    }
    state = .closed
    downloadTask?.cancel()
    downloadTask = nil
  }

  private static let interruptedDownloadMessage = "下载请求已中断，请检查保存结果后再重试。"

  private static func serverFinished(_ error: Error) -> Bool {
    switch error as? APIError {
    case .serverMessage, .authenticationChallenge, .confirmedForbidden, .unauthorized,
      .credentialsRejected, .decodingError, .mfaUnsupported:
      return true
    case .gatewayStatus, .networkError, .invalidURL, .backendVersionUnavailable, .unknown,
      .credentialsUnavailable, .none:
      return false
    }
  }
}
