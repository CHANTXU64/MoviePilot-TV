import Combine
import Foundation

@MainActor
class AddDownloadViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var downloaders: [DownloaderConf] = []
  @Published var directories: [TransferDirectoryConf] = []
  @Published var selectedDownloader: String?
  @Published var selectedDirectory: String?
  @Published var isLoading = false
  @Published var isSubmitting = false
  @Published var loadErrorMessage: String?
  @Published var errorMessage: String?
  /// 后端要求确认「无法识别媒体信息」时弹出面板内确认弹窗，确认后带 `allow_unrecognized` 重发。
  @Published var isShowingUnrecognizedConfirmation = false
  /// 确认弹窗的正文，与 Web 确认弹窗一致。
  static let unrecognizedConfirmationMessage = "无法识别此资源的媒体信息，是否仍要下载？"
  /// 官方后端 v3.0.0 起同时提供 `requires_confirmation` 与 `allow_unrecognized`
  /// （提交 0069d04b1）；v2.15.6 两者都没有。
  nonisolated static let unrecognizedConfirmationMinimumBackendVersion = "v3.0.0"
  /// 提交时所属的会话已经不是当前会话（换账号、登出重登、权限变化）时显示。
  nonisolated static let sessionChangedMessage = "登录状态或权限已变化，请重新添加下载。"

  /// 已解析且不低于 v3.0.0 才弹确认；读不出版本、解析不了或更低版本都按原错误处理，
  /// 不提示、不重发，旧版本用户看到的仍是改动前的「无法识别媒体信息」。
  nonisolated static func supportsUnrecognizedConfirmation(backendVersion: String?) -> Bool {
    BackendVersionGate.isAvailable(
      since: unrecognizedConfirmationMinimumBackendVersion, backendVersion: backendVersion)
  }

  // 高级选项。媒体类型只决定能否手填 ID，不进入请求；来源与 ID 优先沿用媒体自带的完整身份。
  @Published var mediaType = ""
  @Published private(set) var mediaSource: MediaSearchSource
  @Published var mediaId: String = ""

  let torrent: TorrentInfo
  let media: MediaInfo?
  var onSuccess: (() -> Void)?
  private let apiService: APIService
  /// 待确认的那份请求体。确认时必须原样重发，不能重新读界面。
  private struct PendingConfirmation {
    /// 被拒的那份请求体，确认时原样重发。
    let payload: AddDownloadRequest
    /// 提交时的会话快照，发请求前用它判断这次重发是否还属于同一个会话。
    let session: APIServiceSessionSnapshot
  }
  private var pendingConfirmation: PendingConfirmation?

  init(
    torrent: TorrentInfo,
    media: MediaInfo? = nil,
    onSuccess: (() -> Void)? = nil,
    apiService: APIService = .shared
  ) {
    self.torrent = torrent
    self.media = media
    self.onSuccess = onSuccess
    self.apiService = apiService
    let ownSource = media?.source.flatMap(MediaSearchSource.init(rawValue:))
    self.mediaSource = ownSource
      ?? MediaSearchSource(rawValue: apiService.settings?.RECOGNIZE_SOURCE ?? "") ?? .themoviedb
    self.mediaId = ownSource == nil ? "" : MediaIdentifier.normalizedString(media?.media_id) ?? ""
    self.mediaType = media.flatMap(ManualMediaSelection.typeName(for:)) ?? ""
  }

  // 目标目录的计算属性（URI 格式）
  //
  // F-135：内建「自动」选项的 value 就是空串，所以空目录不能进这个列表 ——
  // 本地空目录会和「自动」撞成同一个 ID，远程空目录则会生成 `"qb:"` 这种并不存在的路径
  // （用户选中后提交会被后端拒绝）。因此必须**先 trim、再丢空、最后去重**：顺序反过来的话
  // 纯空白路径会活下来变成选项。这样处理后「自动」在结果中天然唯一，无需额外占位。
  // `storage` 缺省即本地目录，与 Web `convertToUri` 的 undefined/null/local 三态一致。
  var targetDirectories: [String] {
    let uris = directories.compactMap { item -> String? in
      guard
        let path = item.download_path?.trimmingCharacters(in: .whitespacesAndNewlines),
        !path.isEmpty
      else { return nil }
      guard let storage = item.storage, storage != "local" else { return path }
      return "\(storage):\(path)"
    }
    var seen = Set<String>()
    return uris.filter { seen.insert($0).inserted }
  }

  var isMediaIdValid: Bool {
    mediaSource.isValidManualId(mediaId)
  }

  /// 切换来源时清空上一来源的 ID，避免同一编号被当作新来源提交。
  func selectMediaSource(_ source: MediaSearchSource) {
    guard mediaSource != source else { return }
    mediaSource = source
    mediaId = ""
  }

  /// 按名称查询选中后，同步媒体类型，保持类型与 ID 一致。
  func selectManualMedia(_ media: MediaInfo, mediaId: String) {
    self.mediaId = mediaId
    if let typeName = ManualMediaSelection.typeName(for: media) {
      mediaType = typeName
    }
  }

  func loadData() async {
    // 连按「重试」只跑一轮，迟到的失败不会盖掉已经加载好的结果。
    guard !isLoading else { return }
    loadErrorMessage = nil
    guard apiService.accessPolicy.canAddDownload else {
      clearLoadedOptions()
      return
    }

    let sessionSnapshot = apiService.sessionSnapshot()
    isLoading = true
    defer { isLoading = false }

    do {
      async let downloadersTask = apiService.fetchDownloadClients()
      async let directoriesTask = apiService.fetchDirectories()
      let (fetchedDownloaders, fetchedDirectories) = try await (
        downloadersTask, directoriesTask
      )
      guard apiService.isSessionUnchanged(from: sessionSnapshot),
        apiService.accessPolicy.canAddDownload
      else {
        clearLoadedOptions()
        return
      }

      downloaders = fetchedDownloaders
      directories = fetchedDirectories
    } catch {
      Logger.error("Failed to load add-download options: \(error)")
      loadErrorMessage = "下载设置没有加载完成，请重试。"
    }
  }

  private func clearLoadedOptions() {
    downloaders = []
    directories = []
    selectedDownloader = nil
    selectedDirectory = nil
  }

  func addDownload() async {
    guard !isSubmitting else { return }
    guard apiService.accessPolicy.canAddDownload else {
      errorMessage = "没有权限"
      return
    }
    errorMessage = nil
    // 上一次的确认请求已经作废：重新提交一律按当前设置重新走识别。
    pendingConfirmation = nil
    isShowingUnrecognizedConfirmation = false
    guard isMediaIdValid else {
      errorMessage = MediaSearchSource.invalidManualIdMessage
      return
    }
    isSubmitting = true
    defer { isSubmitting = false }
    await performSubmit(
      makePayload(), allowsConfirmation: true, session: apiService.sessionSnapshot())
  }

  /// 用户在确认弹窗里按「继续下载」。这里必须**同步**取走待确认请求再异步提交：
  /// 弹窗按钮回调如果只排一个异步任务，关闭弹窗触发的 `dismissedUnrecognizedConfirmation()`
  /// 可能先跑，把还没被消费的请求清掉，用户点了确认却什么都不发生。
  @discardableResult
  func confirmUnrecognizedDownload() -> Task<Void, Never>? {
    guard !isSubmitting, let pending = pendingConfirmation else { return nil }
    pendingConfirmation = nil
    isShowingUnrecognizedConfirmation = false
    // 同步占住提交态，避免弹窗关闭到任务启动之间的空窗被再点一次。
    isSubmitting = true
    return Task {
      defer { isSubmitting = false }
      await performSubmit(
        pending.payload.allowingUnrecognizedMedia(),
        allowsConfirmation: false,
        session: pending.session)
    }
  }

  /// 用户在确认弹窗里按「取消」：什么都不发，面板保持原样。
  func cancelUnrecognizedDownload() {
    pendingConfirmation = nil
    isShowingUnrecognizedConfirmation = false
  }

  /// 弹窗被系统关掉（例如按 Menu）时丢掉待确认请求，避免它留到下一次提交。
  func dismissedUnrecognizedConfirmation() {
    guard !isShowingUnrecognizedConfirmation else { return }
    pendingConfirmation = nil
  }

  /// 真正发一次添加下载。`allowsConfirmation` 只给首次提交：用户确认过的重发不再二次弹窗，
  /// 后端仍然要求确认时按失败处理。提交态由调用方持有。
  private func performSubmit(
    _ payload: AddDownloadRequest, allowsConfirmation: Bool, session: APIServiceSessionSnapshot
  ) async {
    // 发请求前核对一次会话快照：从确认回调到任务真正执行之间可能换了账号或重新登录。
    // 请求会带当前会话的凭据，所以这一步必须在真正发出之前。
    guard apiService.isSessionUnchanged(from: session) else {
      Logger.warning("Add-download cancelled before request: session changed")
      errorMessage = Self.sessionChangedMessage
      return
    }
    do {
      let (success, message, requiresConfirmation) = try await apiService.addDownload(
        payload: payload)
      if success {
        onSuccess?()
      } else if allowsConfirmation, requiresConfirmation,
        Self.supportsUnrecognizedConfirmation(backendVersion: apiService.settings?.BACKEND_VERSION)
      {
        // 识别失败但后端允许确认后继续：不当成错误显示，交给面板弹确认。
        Logger.warning("Add-download requires confirmation for unrecognized media")
        pendingConfirmation = PendingConfirmation(payload: payload, session: session)
        isShowingUnrecognizedConfirmation = true
      } else {
        Logger.error("Add-download request returned false: \(message ?? "no backend message")")
        errorMessage = Self.failureMessage(message)
      }
    } catch is CancellationError {
      return
    } catch {
      Logger.error("Failed to add download: \(error)")
      errorMessage = APIError.failureText(error, fallback: "暂时无法添加下载，请稍后重试。")
    }
  }

  private static func failureMessage(_ message: String?) -> String {
    guard
      let message = message?.trimmingCharacters(in: .whitespacesAndNewlines),
      !message.isEmpty
    else { return "暂时无法添加下载，请稍后重试。" }
    return message
  }

  /// 当前界面状态对应的请求体。媒体类型只控制能否手填 ID，不进请求。
  private func makePayload() -> AddDownloadRequest {
    let normalizedMediaId = mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
    return AddDownloadRequest(
      torrent_in: torrent,
      downloader: selectedDownloader,
      save_path: selectedDirectory,
      media_in: media,
      tmdbid: nil,
      doubanid: nil,
      bangumiid: nil,
      anilistid: nil,
      media_source: normalizedMediaId.isEmpty ? nil : mediaSource.rawValue,
      media_id: normalizedMediaId.isEmpty ? nil : normalizedMediaId
    )
  }
}
