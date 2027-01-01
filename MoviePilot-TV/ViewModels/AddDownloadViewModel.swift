import Combine
import Foundation

@MainActor
class AddDownloadViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var downloaders: [DownloaderConf] = []
  @Published var directories: [DownloadDirectory] = []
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
  /// v3.0.0 起支持用种子身份预填下载和确认未识别资源。
  nonisolated static let v3DownloadMinimumVersion = "v3.0.0"
  /// 提交时所属的会话已经不是当前会话（换账号、登出重登、权限变化）时显示。
  nonisolated static let sessionChangedMessage = "登录状态或权限已变化，请重新添加下载。"

  // 未关联时可直接手填。已有 media_in 时，修改后要先取回并核对完整媒体。
  @Published var mediaType = ""
  @Published private(set) var mediaSource: MediaSearchSource
  @Published var mediaId: String = ""

  let torrent: TorrentInfo
  let originalMedia: MediaInfo?
  @Published private(set) var replacement: MediaInfo?
  var media: MediaInfo? { replacement ?? originalMedia }

  var canReplaceMedia: Bool {
    guard let originalMedia, apiService.accessPolicy.canReadMediaMetadata else { return false }
    return ![originalMedia.type, torrent.category].contains { value in
      ["音乐", "music"].contains(MediaIdentifier.normalizedString(value)?.lowercased() ?? "")
    }
  }

  private typealias MediaFields = (source: MediaSearchSource, id: String, type: String)
  private let defaultMediaSource: MediaSearchSource
  private var mediaFields: MediaFields { (mediaSource, mediaId, mediaType) }
  private var checkedFields: MediaFields? {
    guard let media else { return nil }
    let identity = media.identity
    return (
      MediaSearchSource(videoSource: identity?.source) ?? defaultMediaSource,
      identity?.mediaId ?? "",
      ManualMediaSelection.typeName(for: media) ?? ""
    )
  }

  var needsMediaCheck: Bool {
    guard let checkedFields else { return false }
    return mediaFields != checkedFields
  }

  private func resetMediaFields() {
    guard let checkedFields else { return }
    (mediaSource, mediaId, mediaType) = checkedFields
    errorMessage = nil
  }

  func restoreMedia() {
    guard !isSubmitting else { return }
    replacement = nil
    resetMediaFields()
  }

  enum ReplacementError: String, LocalizedError {
    case invalidID = "请填写有效的影视编号。"
    case mismatch = "查到的媒体与所选来源、编号或类型不符，请重新选择。"

    var errorDescription: String? { rawValue }
  }

  /// 只规范化来源明确按整数或小写编号处理的 ID，插件编号保留原值。
  private func replacementID(_ raw: String?, source: MediaSearchSource) -> String? {
    guard let id = MediaIdentifier.normalizedString(raw), source.isValidManualId(id) else { return nil }
    switch source {
    case .imdb: return id.lowercased()
    case .themoviedb, .bangumi, .anilist:
      guard id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
      return MediaIdentifier.validNumericIdentifier(Int(id)).map(String.init)
    default: return id
    }
  }

  /// 完整替换 media_in，避免旧季号、剧集组或其他来源的辅助编号留在新媒体中。
  func replaceMedia() async throws {
    try Task.checkCancellation()
    let selection = mediaFields
    let (source, rawID, type) = selection
    guard canReplaceMedia, !isSubmitting, let id = replacementID(rawID, source: source),
      ManualMediaSelection.typeName(from: type) != nil
    else { throw ReplacementError.invalidID }
    let session = apiService.sessionSnapshot()
    let query = MediaInfo(source: source.rawValue, media_id: id, type: type)
    let result = try await apiService.fetchMediaDetail(media: query, storesInDetailCache: false)
    try Task.checkCancellation()
    guard apiService.isSessionUnchanged(from: session), canReplaceMedia, !isSubmitting,
      selection == mediaFields else {
      throw CancellationError()
    }
    guard let identity = result.identity, identity.source == source.rawValue,
      replacementID(identity.mediaId, source: source) == id,
      ManualMediaSelection.typeName(for: result) == type, result.resourceSearchTitle != nil
    else { throw ReplacementError.mismatch }
    replacement = result
    resetMediaFields()
  }

  let canEditVideoIdentity: Bool
  var showsManualMediaFields: Bool {
    // 自动类型下的预填项在清空、切换来源时仍要保留输入框和焦点。
    canEditVideoIdentity && (!mediaType.isEmpty || torrent.media_id != nil || !mediaId.isEmpty)
  }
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
    apiService: APIService
  ) {
    self.originalMedia = media
    self.onSuccess = onSuccess
    self.apiService = apiService
    defaultMediaSource = MediaSearchSource(videoSource: apiService.settings?.RECOGNIZE_SOURCE) ?? .themoviedb
    // 音乐分类不接收影视身份。影视资源中混入的音乐来源只丢弃其编号，不改变资源类型。
    let category = torrent.category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    canEditVideoIdentity = media == nil && category != "音乐" && category != "music"
    let canPrefill = canEditVideoIdentity && apiService.backendVersion.supportsReading(Self.v3DownloadMinimumVersion)
    if canPrefill, let torrentSource = MediaSearchSource(videoSource: torrent.media_source),
      let id = MediaIdentifier.normalizedString(torrent.media_id), torrentSource.isValidManualId(id)
    {
      self.mediaSource = torrentSource
      self.mediaId = id
      var identified = torrent
      identified.media_source = torrentSource.rawValue
      identified.media_id = id
      self.torrent = identified
    } else {
      self.mediaSource = defaultMediaSource
      self.torrent = torrent.withoutMediaIdentity
    }
    self.mediaType = canPrefill ? ManualMediaSelection.typeName(from: torrent.category) ?? "" : ""
    resetMediaFields()
  }

  var directoryOptions: [PickerOption<String>] { DownloadDirectory.choices(directories, for: .download) }

  var isMediaIdValid: Bool {
    if needsMediaCheck, let id = MediaIdentifier.normalizedString(mediaId) {
      return replacementID(id, source: mediaSource) != nil
    }
    return !canEditVideoIdentity || mediaSource.isValidManualId(mediaId)
  }

  var canCheckMedia: Bool {
    canReplaceMedia && needsMediaCheck && !mediaType.isEmpty
      && replacementID(mediaId, source: mediaSource) != nil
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
      async let downloadersTask = apiService.fetchDownloadClientsOptions()
      async let directoriesTask = apiService.fetchDownloadDirectoriesOptions()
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
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: sessionSnapshot),
        apiService.accessPolicy.canAddDownload else { return }
      Logger.error("Failed to load add-download options: \(error)")
      loadErrorMessage = APIError.readFailureText(error, fallback: "下载设置没有加载完成，请重试。")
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
    guard !needsMediaCheck else {
      errorMessage = "请先核对关联媒体。"
      return
    }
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
      } else if allowsConfirmation, requiresConfirmation, payload.media_in == nil,
        apiService.backendVersion.supportsReading(Self.v3DownloadMinimumVersion)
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

  /// 只有面板中可编辑的影视身份才作为手动识别参数提交。
  private func makePayload() -> AddDownloadRequest {
    let normalizedMediaId = canEditVideoIdentity ? MediaIdentifier.normalizedString(mediaId) : nil
    // 清空或改选后，嵌套种子不能再携带原身份。
    let keepsIdentity = torrent.media_source == mediaSource.rawValue && torrent.media_id == normalizedMediaId
    return AddDownloadRequest(
      torrent_in: keepsIdentity ? torrent : torrent.withoutMediaIdentity,
      downloader: selectedDownloader,
      save_path: selectedDirectory,
      media_in: media,
      tmdbid: nil,
      doubanid: nil,
      bangumiid: nil,
      anilistid: nil,
      media_source: normalizedMediaId == nil ? nil : mediaSource.rawValue,
      media_id: normalizedMediaId
    )
  }
}
