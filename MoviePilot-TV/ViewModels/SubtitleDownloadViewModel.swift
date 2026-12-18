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

  /// 压缩包逐个保存字幕。即使收到业务失败回执，也可能已有文件落盘。
  enum RemoteExchange: Equatable {
    case pending
    case succeeded
    case failed(APIError.WriteFailure)
  }

  let subtitle: SubtitleInfo
  @Published private(set) var state: State = .editing
  @Published private(set) var remoteExchange: RemoteExchange = .pending
  @Published private(set) var mediaSource: MediaSearchSource
  @Published var mediaId: String
  @Published private(set) var selectedSavePath: String?
  @Published private(set) var directories: [DownloadDirectory] = []
  @Published private(set) var directoryError: String?
  @Published private(set) var isLoadingDirectories = false

  private let onDownloaded: (String?) -> Void
  let apiService: APIService
  private let session: APIServiceSessionSnapshot
  private var downloadTask: Task<Void, Never>?
  private var sessionSubscription: AnyCancellable?

  init(
    subtitle: SubtitleInfo, request: SubtitleSearchRequest,
    apiService: APIService, session: APIServiceSessionSnapshot? = nil,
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
    apiService.isSessionUnchanged(from: session) && apiService.accessPolicy.canSearchResources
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

  /// 下载成功后的第二行说明。只有 `.completed` 时有值；第一行「字幕已下载」由面板固定显示。
  /// MoviePilot 把字幕存进下载目录、用站点原名，媒体服务器按文件名对不上，播放时看不到，所以要说清楚这一步。
  var completionDetail: String? {
    guard case .completed = state else { return nil }
    return "由 MoviePilot 整理后，播放时才能看到。"
  }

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
    let task = Task { [weak self, apiService, session, subtitle] in
      defer { self?.downloadTask = nil }
      do {
        let files = try await apiService.downloadSubtitle(
          subtitle: subtitle, mediaSource: target.identity.source,
          mediaId: target.identity.mediaId, savePath: target.savePath
        )
        // 正常返回说明同步下载接口已经结束。先记下这个事实，再决定能否把成功显示出来。
        guard let self else { return }
        self.remoteExchange = .succeeded
        guard apiService.isSessionUnchanged(from: session),
          self.state == .submitting(target) else { return }
        // 超时会直接取消任务。响应已经回来也不能把已取消的下载显示成成功。
        guard !Task.isCancelled else {
          self.state = .failed(Self.interruptedDownloadMessage)
          return
        }
        if !files.isEmpty {
          // 面板只提示“已下载”，落盘位置记进日志，用户问起时查得到。
          Logger.info("[Subtitle] 字幕已下载：\(files.joined(separator: "、"))")
        }
        self.onDownloaded(subtitle.enclosure)
        self.state = .completed
      } catch {
        guard let self else { return }
        self.remoteExchange = .failed(.init(error))
        guard self.state == .submitting(target) else { return }
        if error is CancellationError || Task.isCancelled {
          self.state = .failed(Self.interruptedDownloadMessage)
        } else {
          self.state = .failed(Self.failureMessage(error))
        }
      }
    }
    downloadTask = task
    return task
  }

  func close() {
    // 成功面板正在滑走时不要切回下载表单，否则会闪一下保存路径、媒体来源那套控件。
    // 下载任务已经结束，保持完成态直到面板释放即可。
    if case .completed = state {
      downloadTask?.cancel()
      downloadTask = nil
      return
    }
    if remoteExchange == .pending {
      remoteExchange = .failed(.unknown)
    }
    state = .closed
    downloadTask?.cancel()
    downloadTask = nil
  }

  private static let interruptedDownloadMessage = "下载请求已中断，请检查保存结果后再重试。"

  /// 压缩包逐个保存字幕。业务失败或结果不明时可能已有文件落盘，要让用户先检查再重试。
  static func failureMessage(_ error: Error) -> String {
    if case APIError.untrustedRedirect = error { return error.localizedDescription }
    switch APIError.WriteFailure(error) {
    case .unknown:
      return serverReason(error) + "字幕下载结果暂时无法确认，请检查保存结果后再重试。"
    case .businessFailure:
      return serverReason(error) + "可能已保存部分字幕，请检查保存结果后再重试。"
    case .notSent, .rejected:
      return APIError.failureText(error, fallback: error.localizedDescription)
    }
  }

  /// 只保留服务器给的原因。传输层描述对用户没有帮助。
  private static func serverReason(_ error: Error) -> String {
    let message: String? = switch error {
    case APIError.serverMessage(let message), APIError.httpStatus(_, let message?, _): message
    default: nil
    }
    guard var reason = trimmedNonEmpty([message]) else { return "" }
    if let last = reason.last, !"。！？.!?".contains(last) { reason += "。" }
    return reason
  }
}
