import Combine
import SwiftUI

enum ReorganizePreviewOutcome: Equatable {
  case notGenerated
  case generated(allSucceeded: Bool)

  var shouldPresent: Bool {
    if case .generated = self { return true }
    return false
  }
}

/// 手动整理方式的版本能力。`reflink`（引用链接）从后端 v3.1.9 起由整理链路支持；
/// 更早的版本会以「不支持的整理方式」拒绝执行，因此不在旧后端上展示该选项。
enum ReorganizeTransferCapability {
  static let redoMinimumVersion = "v2.15.1"
  static let reflinkMinimumBackendVersion = "v3.1.9"

  static func supportsReflink(backendVersion: BackendVersion) -> Bool {
    BackendVersionGate.isAvailableForReading(since: reflinkMinimumBackendVersion, version: backendVersion)
  }

  /// 跨存储实例过滤与实例引用从 v3.3.0 起由后端和 Web 一起提供。
  static let crossStorageMinimumBackendVersion = "v3.3.0"

  /// 跨存储实例时不可用的整理方式：硬链接、软链接和引用链接都要求源与目标在同一存储实例内。
  /// Web 整理对话框在 v3.3.0 起同样按源、目标存储过滤这三项。
  static let crossStorageUnsupportedTypes: Set<String> = ["link", "softlink", "reflink"]

  /// 手动整理可选的整理方式，顺序与 Web 整理对话框一致；`reflink` 仅在 v3.1.9+ 出现。
  static func availableTransferTypes(
    backendVersion: BackendVersion,
    crossStorage: Bool = false
  ) -> [String] {
    var types = ["", "copy", "move", "link", "softlink"]
    if supportsReflink(backendVersion: backendVersion) {
      types.append("reflink")
    }
    if crossStorage {
      types.removeAll { crossStorageUnsupportedTypes.contains($0) }
    }
    return types
  }

  static func normalizedTransferType(_ transferType: String?) -> String {
    transferType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// 空字符串表示「自动」，始终视为当前可选；具体方式必须出现在当前版本的选项里。
  static func allows(
    _ transferType: String?,
    backendVersion: BackendVersion,
    crossStorage: Bool = false
  ) -> Bool {
    availableTransferTypes(backendVersion: backendVersion, crossStorage: crossStorage)
      .contains(normalizedTransferType(transferType))
  }

  static func title(for transferType: String) -> String {
    switch normalizedTransferType(transferType) {
    case "": return "自动"
    case "copy": return "复制"
    case "move": return "移动"
    case "link": return "硬链接"
    case "softlink": return "软链接"
    case "reflink": return "引用链接"
    default:
      let normalized = normalizedTransferType(transferType)
      return normalized.isEmpty ? transferType : normalized
    }
  }
}

@MainActor
class ReorganizeViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var form: ReorganizeForm
  @Published var directories: [TransferDirectoryConf] = []
  @Published var storages: [StorageConf] = []
  /// 目录加载出来之前也有「自动」，菜单行不会显示成「未选择」。
  @Published var isLoading = true
  @Published var isSubmitting = false
  @Published var isPreviewing = false
  @Published var previewData: ManualTransferPreviewData?
  @Published var episodeGroups: [EpisodeGroup] = []
  @Published var isEpisodeGroupsLoading = false
  @Published var isEpisodeDetailDisabled = false  // 视图绑定，表示“指定集数”是否禁用
  @Published var mediaSource: MediaSearchSource
  @Published var mediaId: String
  @Published private(set) var usesDefaultSource = true
  @Published private var match: (query: TransferTargetQuery, target: MatchedTransferTarget)?
  private struct Submission {
    let forms: [ReorganizeForm]
    let version: BackendVersion
  }
  @Published private var pendingSubmission: Submission?
  var confirmation: [ReorganizeForm]? { pendingSubmission?.forms }
  @Published private(set) var results: [(logID: Int, receipt: TransferSubmissionResult)] = []
  @Published private(set) var unconfirmed = false

  private var hasAcceptedResults: Bool { results.contains { $0.receipt.accepted } }

  // 后端先清理旧目标和历史，再尝试入队。即使全部失败，原记录也可能已失效。
  var needsRefresh: Bool {
    unconfirmed || hasAcceptedResults || results.contains { $0.logID > 0 }
  }

  var showsReport: Bool {
    unconfirmed || results.contains { !$0.receipt.fullyQueued } || (needsRefresh && errorMessage != nil)
  }

  func closeReport() {
    guard !needsRefresh else { return }
    results = []
  }

  func prepareSubmission() {
    guard !isSubmitting, !isPreviewing, !needsRefresh, confirmation == nil else { return }
    pendingSubmission = Submission(forms: preparedSubmissionForms(), version: backendVersion)
  }

  func cancelConfirmation() { pendingSubmission = nil }

  @Published var errorMessage: String?
  @Published var loadErrorMessage: String?
  @Published var mutationRetryMessage: String?

  private let apiService: APIService
  private let validateBeforeSubmit: (() async throws -> String?)?
  private let onHistoryChanged: (() -> Void)?
  private let previewRequest: (ReorganizeForm) async throws -> ManualTransferPreviewData
  private let sourceSession: APIServiceSessionSnapshot?
  private var cancellables = Set<AnyCancellable>()

  private var logIds: [Int] = []
  private let history: [Int: TransferHistory]
  /// 历史重做按每条记录的实际来源判断跨存储，缺省存储按本地处理。
  private let sourceStorages: [String?]
  private let explicitTargetStorage: String?
  /// 即使旧协议下的提交值是 nil，也保留它来自哪条目录，便于版本刷新时重算。
  private var inferredStorage: (path: String, value: String?)?
  /// 整理方式是否由用户在面板里手动选过。目录默认值和版本刷新补入的值都不算，
  /// 切换目录/存储时可以被新默认值替换；手选值保持不动。只比较字符串分不出来源。
  private var transferTypeIsUserChosen = false
  /// nil 表示还没收到初值，.unknown 表示已收到但没有可读版本。
  private var observedBackendVersion: BackendVersion?
  /// 上一轮门禁文案。用户改到合法方式后，只清掉仍然等于这句的底部错误，避免提示残留。
  private var presentedTransferTypeGateMessage: String?

  // 用于视图判断当前是否是对历史记录发起整理
  var isFromHistory: Bool {
    return !logIds.isEmpty
  }

  private var canTransfer: Bool {
    // 批量提交拆成逐条请求，单条则以实际发送的表单为准。
    let access = apiService.accessPolicy
    if logIds.count > 1 {
      return logIds.allSatisfy { access.canTransfer(fromHistory: $0 != 0) }
    }
    return access.canTransfer(fromHistory: form.logid != 0)
  }

  var isMediaIdValid: Bool {
    mediaSource.isValidManualId(mediaId)
  }

  /// 存储显示名：名称重复时补上类型，名称和类型都重复时再补序号。
  /// 目标存储下拉和目录选项共用同一份名字，避免两处对同一个实例叫法不同。
  private var storageDisplayNames: [String: String] {
    var nameCounts: [String: Int] = [:]
    for storage in storages {
      nameCounts[storage.name, default: 0] += 1
    }
    var seenTitles: [String: Int] = [:]
    // 选项接口偶尔不列本地实例；本地 ID 固定是 `local`，仍按「本地」显示。
    var names: [String: String] = ["local": "本地"]
    for storage in storages {
      var title = storage.name
      if (nameCounts[storage.name] ?? 0) > 1 {
        // 类型标识（alipan/u115）是内部枚举，用户看不懂，重名只用序号区分。
        let ordinal = (seenTitles[storage.name] ?? 0) + 1
        seenTitles[storage.name] = ordinal
        title += " · \(ordinal)"
      }
      names[storage.reference] = title
    }
    return names
  }

  /// 目标存储选项。v3.3.0 起同一类型可以有多个实例，选择值必须是实例引用。
  var targetStorageOptions: [PickerOption<String>] {
    let names = storageDisplayNames
    var options = storages.map {
      PickerOption(title: names[$0.reference] ?? $0.name, value: $0.reference)
    }
    // 选项接口没列本地时补一项：只要目录用到本地或当前选的就是本地，就让「本地」常驻，
    // 否则切到别的存储后它会从菜单里消失，只能再挑一条本地目录才能回来。
    let hasLocal = storages.contains { $0.reference == "local" }
    let usesLocal =
      form.target_storage == "local"
      || directoryEntries.contains { $0.identity == "local" }
    if !hasLocal, usesLocal {
      options.insert(PickerOption(title: "本地", value: "local"), at: 0)
    }
    return options
  }

  /// 目标存储的显示值：旧记录和旧目录存的是类型别名，先解析成当前配置的实例引用再显示，
  /// 否则下拉里没有匹配项、行右侧会直接显示 `alipan` 这类原始标识。提交值本身不改写。
  var targetStorageSelection: String? {
    guard
      let raw = form.target_storage?.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty
    else { return nil }
    return resolvedStorageReference(raw) ?? raw
  }

  /// 目的目录选项。v3.3.0 起同一路径可能挂在多个存储实例下：选项按已选存储过滤，
  /// 存储为「自动」时列出全部；同路径多条用「路径 · 存储名」区分并把存储身份编进选项值，
  /// 否则 Picker 里会出现两个完全相同的值。
  var targetDirectoryOptions: [PickerOption<String>] {
    let selected = resolvedStorageReference(form.target_storage)
    let filtered = selected.map { target in
      directoryEntries.filter { $0.identity == target }
    } ?? directoryEntries
    var pathCounts: [String: Int] = [:]
    for entry in filtered {
      pathCounts[entry.path, default: 0] += 1
    }
    let options: [PickerOption<String>] = filtered.sorted {
      $0.path == $1.path ? $0.storageTitle < $1.storageTitle : $0.path < $1.path
    }.map { entry in
      let duplicated = (pathCounts[entry.path] ?? 0) > 1
      return PickerOption(
        title: duplicated ? "\(entry.path) · \(entry.storageTitle)" : entry.path,
        value: duplicated
          ? "\(entry.identity)\(Self.directoryValueSeparator)\(entry.path)"
          : entry.path)
    }
    return [PickerOption(title: "自动", value: "")] + options
  }

  /// 目录选择值：路径没匹配到选项时原样返回，避免把用户已有的路径洗掉。
  var targetDirectorySelection: String {
    let path = normalizedPath(form.target_path)
    guard !path.isEmpty else { return "" }
    let selected = resolvedStorageReference(form.target_storage)
    let matched = targetDirectoryOptions.first { option in
      let parsed = Self.parseDirectoryOptionValue(option.value)
      guard parsed.path == path else { return false }
      guard let selected else {
        // 存储读不出时不挑带身份的选项，宁可显示原路径，也不能让界面指向某个实例而表单仍是未知引用。
        return parsed.storage == nil
      }
      return parsed.storage == nil || parsed.storage == selected
    }
    return matched?.value ?? path
  }

  /// 目录配置按「路径 + 存储实例」去重后的条目；`library_storage` 缺失按本地处理，与 Web 一致。
  private struct DirectoryEntry {
    let path: String
    /// 用于选项值、过滤和去重的稳定身份。
    let identity: String
    let storageTitle: String
  }

  private var directoryEntries: [DirectoryEntry] {
    var seen = Set<String>()
    var entries: [DirectoryEntry] = []
    for directory in directories {
      let path = normalizedPath(directory.library_path)
      guard !path.isEmpty else { continue }
      let identity = directoryStorageIdentity(directory.library_storage)
      guard seen.insert("\(identity)\(Self.directoryValueSeparator)\(path)").inserted else { continue }
      entries.append(
        DirectoryEntry(
          path: path,
          identity: identity,
          storageTitle: storageTitle(for: identity)))
    }
    return entries
  }

  private func directoryStorageIdentity(_ rawStorage: String?, in options: [StorageConf]? = nil) -> String {
    let value = rawStorage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !value.isEmpty else { return "local" }
    return resolvedStorageReference(value, in: options) ?? value
  }

  func storageTitle(for identity: String) -> String {
    storageDisplayNames[resolvedStorageReference(identity) ?? identity] ?? identity
  }

  private func normalizedPath(_ value: String?) -> String {
    value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  /// 目录选项值里用单元分隔符携带存储身份，路径本身不会包含它。
  private static let directoryValueSeparator: Character = "\u{1F}"

  private static func parseDirectoryOptionValue(_ value: String) -> (path: String, storage: String?) {
    guard let separator = value.firstIndex(of: directoryValueSeparator) else {
      return (value, nil)
    }
    let storage = String(value[value.startIndex..<separator])
    let path = String(value[value.index(after: separator)...])
    return (path, storage.isEmpty ? nil : storage)
  }

  /// 把类型别名或实例 ID 解析成已配置存储的稳定引用；解析不到时返回空。
  private func resolvedStorageReference(_ reference: String?, in options: [StorageConf]? = nil) -> String? {
    let storages = options ?? self.storages
    guard
      let value = reference?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty
    else { return nil }
    // 后端把本地实例的 ID 固定为 `local`；即使选项里没列本地，也按已知身份参与比较。
    if value == "local" { return "local" }
    if let storage = storages.first(where: { $0.reference == value }) { return storage.reference }
    // 旧配置和旧记录存的是类型别名，按后端同样的规则解析成首个同类型实例。
    return storages.first(where: { $0.type == value })?.reference
  }

  /// 下载目录与目标存储不是同一实例时，硬链接/软链接/引用链接都无法工作。
  /// 只在 v3.3.0 起生效：Web 也是这个版本才在整理对话框按实例过滤这三项，
  /// 已解析的低版本保持原有选项，避免静默删掉一直可用的整理方式。
  var isCrossStorageTransfer: Bool {
    crossStorageTransfer(
      targetPath: form.target_path,
      targetStorage: form.target_storage,
      backendVersion: backendVersion)
  }

  /// 用明确的目标值和后端版本判断跨存储。订阅回调里不能读 `self.form` / `apiService.settings`，
  /// 两者在 @Published 回调里都还是旧值。
  private func crossStorageTransfer(
    targetPath: String,
    targetStorage: String?,
    backendVersion: BackendVersion
  ) -> Bool {
    guard
      BackendVersionGate.isAvailableForReading(
        since: ReorganizeTransferCapability.crossStorageMinimumBackendVersion,
        version: backendVersion)
    else { return false }
    // 与 updateForm 共用同一套匹配语义；歧义或没有目录时不猜来源。
    let path = normalizedPath(targetPath)
    let directory: TransferDirectoryConf?
    if case .matched(let matched) = directoryMatch(forPath: path, targetStorage: targetStorage) {
      directory = matched
    } else {
      directory = nil
    }
    guard
      let target =
        resolvedStorageReference(targetStorage)
        ?? resolvedStorageReference(directory?.library_storage)
    else { return false }
    // 历史记录自带源存储；其余入口只有匹配到下载目录时才知道源，凭空猜会误删选项。
    let rawSources: [String?]
    if !sourceStorages.isEmpty {
      rawSources = sourceStorages
    } else if let directory {
      rawSources = [directory.storage]
    } else {
      return false
    }
    // 缺失按本地处理（后端 `FileURI.storage` 默认 `local`）；已不存在的实例 ID 原样保留参与比较，
    // 不能悄悄当成同存储。
    let sources: [String] = rawSources.map { raw in
      guard let value = normalizedPath(raw).nonEmpty else { return "local" }
      return resolvedStorageReference(value) ?? value
    }
    guard !sources.isEmpty else { return false }
    return sources.contains { $0 != target }
  }

  /// 手动整理可选的整理方式；`reflink` 仅后端 v3.1.9 起出现，跨存储时不提供链接类方式。
  var transferTypes: [String] {
    ReorganizeTransferCapability.availableTransferTypes(
      backendVersion: backendVersion,
      crossStorage: isCrossStorageTransfer)
  }

  /// 选择器实际列出的整理方式。目录配置的方式当前不可用时去掉「自动」：
  /// 请求省略整理方式后，服务端会改用该目录的 `transfer_type`。
  var selectableTransferTypes: [String] {
    var types = transferTypes
    if unavailableDirectoryTransferType != nil {
      types.removeAll { $0.isEmpty }
    }
    let explicit = ReorganizeTransferCapability.normalizedTransferType(form.transfer_type)
    if !explicit.isEmpty, !types.contains(explicit) {
      types.append(explicit)
    }
    return types
  }

  /// 选了当前后端或当前存储组合不支持的整理方式，或目录配置的方式不受支持且表单仍是「自动」时，阻止预览和提交。
  var transferTypeGateMessage: String? {
    transferTypeGateMessage(
      for: form,
      backendVersion: backendVersion,
      crossStorage: isCrossStorageTransfer
    )
  }

  init(
    logIds: [Int] = [],
    fileItem: FileItem?,
    targetStorage: String? = nil,
    sourceStorages: [String?] = [],
    records: [TransferHistory] = [],
    validateBeforeSubmit: (() async throws -> String?)? = nil,
    onHistoryChanged: (() -> Void)? = nil,
    sourceSession: APIServiceSessionSnapshot? = nil,
    previewRequest: ((ReorganizeForm) async throws -> ManualTransferPreviewData)? = nil,
    apiService: APIService
  ) {
    self.apiService = apiService
    history = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    self.sourceStorages = sourceStorages
    self.validateBeforeSubmit = validateBeforeSubmit
    self.onHistoryChanged = onHistoryChanged
    self.previewRequest = previewRequest ?? { form in
      try await apiService.previewManualTransfer(form: form)
    }
    self.sourceSession = sourceSession
    self.logIds = logIds
    self.explicitTargetStorage = targetStorage?.trimmingCharacters(in: .whitespacesAndNewlines)
      .nonEmpty
    let defaultMediaSource = MediaSearchSource(videoSource: apiService.settings?.RECOGNIZE_SOURCE) ?? .themoviedb
    self.mediaSource = defaultMediaSource
    self.mediaId = ""

    // 在 init() 中初始化 form，为必须的属性提供默认值
    self.form = ReorganizeForm(
      fileitem: fileItem,
      logid: logIds.first ?? 0,
      target_storage: explicitTargetStorage,
      transfer_type: nil,
      target_path: "",
      min_filesize: 0,
      scrape: nil,
      from_history: false,
      media_source: defaultMediaSource.rawValue
    )

    $form
      .dropFirst()
      .sink { [weak self] form in
        guard let self else { return }
        self.previewData = nil
        // 用发布出来的表单。订阅回调里再读 `self.form` 可能仍是写入前的值。
        self.syncTransferTypeGateFeedback(
          form: form,
          backendVersion: self.backendVersion,
          // 用发布出来的表单值：此时 self.form 还是写入前的值。
          crossStorage: self.crossStorageTransfer(
            targetPath: form.target_path, targetStorage: form.target_storage,
            backendVersion: self.backendVersion)
        )
      }
      .store(in: &cancellables)

    apiService.$settings
      .map { MediaSearchSource(videoSource: $0?.RECOGNIZE_SOURCE) ?? .themoviedb }
      .removeDuplicates()
      .sink { [weak self] source in
        guard let self, self.usesDefaultSource else { return }
        self.applyMediaSource(source, automatic: true)
      }
      .store(in: &cancellables)

    $mediaId
      .dropFirst()
      .sink { [weak self] _ in
        self?.previewData = nil
        self?.form.episode_group = nil
        self?.episodeGroups = []
      }
      .store(in: &cancellables)

    // 监听表单变化以更新“指定集数”的禁用状态
    $form
      // 只关心影响禁用逻辑的字段
      .map(\.episode_format)
      .removeDuplicates()
      .sink { [weak self] _ in
        self?.updateEpisodeDetailDisabledState()
      }
      .store(in: &cancellables)

    // 初始化禁用状态
    updateEpisodeDetailDisabledState()

    // 用这次发布的版本判断是否刚变为支持。同版本的设置刷新不能覆盖用户选的「自动」。
    apiService.backendVersionChanges.prepend(apiService.backendVersion).sink { [weak self] backendVersion in
      guard let self else { return }
      if let inferred = self.inferredStorage, self.form.target_storage == inferred.value,
        self.normalizedPath(self.form.target_path) == inferred.path, let directory = self.matchedDirectory {
        self.applyDirectoryStorage(directory, path: inferred.path)
      }
      self.reapplySupportedDirectoryTransferType(backendVersion: backendVersion)
      self.syncTransferTypeGateFeedback(
        form: self.form,
        backendVersion: backendVersion,
        crossStorage: self.crossStorageTransfer(
          targetPath: self.form.target_path, targetStorage: self.form.target_storage,
          backendVersion: backendVersion)
      )
      self.objectWillChange.send()
    }.store(in: &cancellables)
  }

  /// 路径会决定实际的目标存储和移动方式。打开整理面板与提交核对都直接读取服务器。
  private func readConfig() async throws -> ([TransferDirectoryConf], [StorageConf]) {
    async let dirsTask = apiService.fetchLibraryDirectories()
    async let storagesTask = apiService.fetchStorages()

    let loadedStorages = try await storagesTask
    // 读目录和提交整理走不同的功能级权限：MoviePilot v3.3.5 起
    // `/storage/directories` 走 storage.settings（管理 + 文件管理），从整理记录提交
    // 走 transfer.history（管理 + 历史记录）；v3.0.0–v3.3.4 两者都只要求 manage。
    // 因此「管理开着、单独关掉文件管理」的用户能提交却读不到目录。目录读不到时只
    // 清空目录选项，存储列表和表单仍可用，不能把整个面板判为加载失败
    // （Web 的 ReorganizeDialog 同样 catch 目录错误后继续）。只容忍 403：临时故障
    // 仍交给外层显示错误并允许重试；取消由外层统一处理，不发布本轮结果。
    let loadedDirectories: [TransferDirectoryConf]
    do {
      loadedDirectories = try await dirsTask
    } catch let error as APIError {
      guard case .confirmedForbidden(let statusCode, _) = error, statusCode == 403 else {
        throw error
      }
      Logger.warning("[Reorganize] 没有文件管理权限，目录选项留空: \(error)")
      loadedDirectories = []
    }
    return (loadedDirectories, loadedStorages)
  }

  func loadConfig() async {
    guard canTransfer else {
      clearLoadedConfig()
      isLoading = false
      return
    }
    let sessionSnapshot = apiService.sessionSnapshot()
    loadErrorMessage = nil
    isLoading = true
    defer { isLoading = false }
    do {
      let (loadedDirectories, loadedStorages) = try await readConfig()
      guard apiService.isSessionUnchanged(from: sessionSnapshot), canTransfer
      else {
        clearLoadedConfig()
        return
      }

      self.directories = loadedDirectories
      self.storages = loadedStorages
      // 存储列表决定实例引用和跨存储判断，加载完成后按新配置重算整理方式门禁。
      self.syncTransferTypeGateFeedback(
        form: self.form,
        backendVersion: self.backendVersion,
        crossStorage: self.crossStorageTransfer(
          targetPath: self.form.target_path, targetStorage: self.form.target_storage,
          backendVersion: self.backendVersion)
      )

    } catch is CancellationError {
      // 目录和存储哪个先被取消都一样：不发布、不报错；会话或权限已变才清掉旧配置。
      if !apiService.isSessionUnchanged(from: sessionSnapshot) || !canTransfer {
        clearLoadedConfig()
      }
      return
    } catch {
      clearLoadedConfig()
      // 失败回包只是旧请求的回执：切账号、撤权或任务取消后不能再写错误状态。
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: sessionSnapshot), canTransfer
      else { return }
      Logger.error("Failed to load reorganize options: \(error)")
      loadErrorMessage = APIError.readFailureText(error, fallback: "整理设置加载失败，请重试。")
    }
  }

  private func clearLoadedConfig() {
    directories = []
    storages = []
  }

  var supportsHistoryRules: Bool { backendVersion.supportsReading("v3.3.7") }

  var targetQuery: TransferTargetQuery? {
    guard !isLoading, isFromHistory, logIds.allSatisfy({ $0 > 0 }),
      normalizedPath(form.target_path).isEmpty, apiService.accessPolicy.canMatchHistoryTarget
    else { return nil }
    return TransferTargetQuery(logids: logIds, target_storage: form.target_storage)
  }

  var matchedTarget: MatchedTransferTarget? {
    guard let match, match.query == targetQuery else { return nil }
    return match.target
  }

  var matchDescription: String? {
    guard let target = matchedTarget, let path = target.target_path else { return nil }
    return storageTitle(for: directoryStorageIdentity(target.target_storage)) + " · " + path
  }

  func loadMatchedTarget() async {
    match = nil
    guard let query = targetQuery else { return }
    let session = sourceSession ?? apiService.sessionSnapshot()
    guard apiService.isSessionUnchanged(from: session) else { return }
    // 匹配仅用于提示，失败或多个来源没有统一目的地时仍可按自动规则整理。
    let result = try? await apiService.matchTransferTarget(query)
    guard !Task.isCancelled, query == targetQuery, apiService.isSessionUnchanged(from: session),
      let result, let path = result.target_path, normalizedPath(path) == path,
      query.target_storage == nil || directoryStorageIdentity(query.target_storage) == directoryStorageIdentity(result.target_storage)
    else { return }
    match = (query, result)
  }

  func applyMatchedTarget(_ target: MatchedTransferTarget) {
    guard target == matchedTarget, let path = target.target_path else { return }
    var updated = form
    updated.target_storage = directorySubmissionStorage(target.target_storage)
    updated.target_path = path
    let crossStorage = crossStorageTransfer(
      targetPath: path, targetStorage: updated.target_storage, backendVersion: backendVersion)
    let type = ReorganizeTransferCapability.normalizedTransferType(
      transferTypeIsUserChosen ? form.transfer_type : target.transfer_type)
    guard ReorganizeTransferCapability.allows(
      type, backendVersion: backendVersion, crossStorage: crossStorage)
    else {
      presentTransferTypeGateMessage(unsupportedTransferTypeMessage(for: type, crossStorage: crossStorage))
      return
    }
    errorMessage = nil
    updated.transfer_type = type.nonEmpty
    updated.scrape = target.scrape
    updated.library_type_folder = target.library_type_folder
    updated.library_category_folder = target.library_category_folder
    inferredStorage = (path, updated.target_storage)
    form = updated
    clearInvalidCrossStorageTransferType()
  }

  func submit(background: Bool) async -> Bool {
    guard !isSubmitting else { return false }
    // 预览和整理不同时进行：整理成功会关闭面板，迟到的预览结果没有地方显示。
    guard !isPreviewing, !needsRefresh else { return false }
    let forms = pendingSubmission?.forms ?? preparedSubmissionForms()
    let version = pendingSubmission?.version ?? backendVersion
    pendingSubmission = nil
    guard forms == preparedSubmissionForms() else {
      errorMessage = "整理设置已变化，请重新确认。"
      return false
    }
    results = []
    let snapshot = sourceSession ?? apiService.sessionSnapshot()
    guard apiService.isSessionUnchanged(from: snapshot), canTransfer else { return false }
    errorMessage = nil
    mutationRetryMessage = nil
    if blockedTransferTypeMessage() != nil {
      return false
    }
    guard isMediaIdValid else {
      errorMessage = MediaSearchSource.invalidManualIdMessage
      return false
    }
    isSubmitting = true
    defer {
      isSubmitting = false
      if needsRefresh, apiService.isSessionUnchanged(from: snapshot) { onHistoryChanged?() }
    }
    var sending = false
    let selected = matchedDirectory
    // 目录显示时可以退回原字符串。提交时必须区分已配置的实例与恰好同名的失效引用。
    let storage = selected.flatMap { resolvedStorageReference($0.library_storage) }
    do {
      let requirement = MutationRequirement.transfer(
        reflink: forms.contains { $0.transfer_type == "reflink" },
        storage: forms.contains { $0.target_storage != nil || !$0.target_path.isEmpty },
        redo: forms.contains { $0.logid > 0 })
      return try await apiService.withVerifiedMutation(requiring: requirement, from: version) {
        if let message = try await validateBeforeSubmit?() {
          mutationRetryMessage = message
          return false
        }

        guard apiService.isSessionUnchanged(from: snapshot), canTransfer else {
          throw CancellationError()
        }
        // 表单打开期间也可能换目录配置。只比较所选路径，不能用新默认值改写本次操作。
        if let selected, let target = forms.first {
          let (directories, storages) = try await readConfig()
          try apiService.validateSessionSnapshot(snapshot)
          guard canTransfer else { throw CancellationError() }
          guard case .matched(let current) = directoryMatch(
            forPath: normalizedPath(target.target_path), targetStorage: target.target_storage,
            directories: directories, storages: storages
          ), current == selected, resolvedStorageReference(current.library_storage, in: storages) == storage else {
            errorMessage = "目标目录或存储已变化，未提交整理。请重新打开面板并选择目标目录。"
            return false
          }
        }
        guard forms == preparedSubmissionForms() else {
          throw APIError.requestRejected("整理设置已变化，请重新确认。")
        }
        for submittedForm in forms {
          guard apiService.isSessionUnchanged(from: snapshot) else {
            throw CancellationError()
          }
          try Task.checkCancellation()
          sending = true
          let result = try await apiService.manualTransfer(
            form: submittedForm,
            background: background, previous: history[submittedForm.logid]
          )
          guard apiService.isSessionUnchanged(from: snapshot) else {
            throw CancellationError()
          }
          sending = false
          results.append((submittedForm.logid, result))
        }

        let incomplete = results.filter { !$0.receipt.fullyQueued }
        guard !incomplete.isEmpty else { return true }
        let messages = incomplete.compactMap { MediaIdentifier.normalizedString($0.receipt.message) }
        if results.contains(where: { !$0.receipt.items.isEmpty }) {
          // 明细区分跳过、重试和人工复核，不能统一算成失败。
          errorMessage = nil
        } else if hasAcceptedResults {
          errorMessage = "部分文件已提交整理，请核对结果后单独处理未完成项。"
            + (messages.isEmpty ? "" : "失败原因：" + messages.joined(separator: "；"))
        } else {
          errorMessage = messages.isEmpty ? "整理未受理，请核对整理记录。" : messages.joined(separator: "；")
        }
        return false
      }
    } catch is CancellationError where !sending && results.isEmpty {
      return false
    } catch {
      guard apiService.isSessionUnchanged(from: snapshot) else { return false }
      if !sending, error is CancellationError {
        errorMessage = "整理已中止，请核对已提交的记录。"
        return false
      }
      unconfirmed = sending && APIError.WriteFailure(error) == .unknown
      let prefix = hasAcceptedResults ? "部分文件已提交整理。" : ""
      errorMessage = APIError.failureText(
        error, fallback: prefix + "本次提交未完成，请核对整理记录。", prefix: prefix)
      return false
    }
  }

  @discardableResult
  func preview() async -> ReorganizePreviewOutcome {
    guard !isPreviewing, !isSubmitting else { return .notGenerated }
    guard canTransfer else { return .notGenerated }
    errorMessage = nil
    if blockedTransferTypeMessage() != nil {
      return .notGenerated
    }
    guard isMediaIdValid else {
      errorMessage = MediaSearchSource.invalidManualIdMessage
      return .notGenerated
    }
    isPreviewing = true
    defer { isPreviewing = false }

    let snapshot = apiService.sessionSnapshot()
    let forms = preparedSubmissionForms()
    func stillApplies() -> Bool {
      !Task.isCancelled && apiService.isSessionUnchanged(from: snapshot)
        && forms == preparedSubmissionForms() && transferTypeGateMessage == nil
    }
    var merged = ManualTransferPreviewData.empty
    for submittedForm in forms {
      do {
        guard stillApplies() else { return .notGenerated }
        let data = try await previewRequest(submittedForm)
        guard stillApplies() else { return .notGenerated }
        merged.items.append(contentsOf: data.items)
        if let message = data.message, !message.isEmpty {
          merged.message = [merged.message, message].compactMap(\.self).joined(separator: "；")
        }
      } catch is CancellationError {
        return .notGenerated
      } catch {
        let batchItems = submittedForm.fileitems ?? []
        let batchSource =
          batchItems.count == 1
          ? batchItems[0].path
          : (batchItems.isEmpty ? nil : "共 \(batchItems.count) 个文件")
        merged.items.append(
          ManualTransferPreviewItem(
            source: submittedForm.fileitem?.path ?? batchSource
              ?? "历史记录 \(submittedForm.logid)",
            target: nil,
            target_dir: nil,
            success: false,
            message: error.localizedDescription,
            type: submittedForm.fileitem?.type ?? batchItems.first?.type,
            title: submittedForm.fileitem?.name
              ?? (batchItems.count == 1 ? batchItems.first?.name : nil),
            season: nil,
            episode: nil,
            episode_end: nil,
            part: nil,
            org_string: nil,
            apply_words: nil,
            resource_team: nil,
            customization: nil
          ))
      }
    }

    var seenItems = Set<PreviewItemIdentity>()
    merged.items = merged.items.filter { seenItems.insert(PreviewItemIdentity($0)).inserted }
    let failures = merged.items.filter { !$0.success && $0.overwrite_skipped != true }.count
    let skipped = merged.items.filter { $0.overwrite_skipped == true }.count
    merged.summary = ManualTransferPreviewSummary(
      total: merged.items.count,
      success: merged.items.count - failures - skipped,
      failed: failures
    )
    guard stillApplies() else { return .notGenerated }
    previewData = merged
    if failures > 0 {
      errorMessage = "预览完成，其中 \(failures) 项无法整理。"
    }
    return .generated(allSucceeded: failures == 0)
  }

  private struct PreviewItemIdentity: Hashable {
    let storage: String
    let source: String
    let target: String
    let success: Bool
    let skipped: Bool

    init(_ item: ManualTransferPreviewItem) {
      // v3.1.0 的源存储是身份的一部分；旧响应缺少它时保持原来的单存储语义。
      storage = item.source_storage ?? item.source_item?.storage ?? ""
      source = item.source ?? ""
      target = item.target ?? ""
      success = item.success
      skipped = item.overwrite_skipped == true
    }
  }

  func selectTargetPath(_ value: String) {
    let selection = Self.parseDirectoryOptionValue(value)
    let path = normalizedPath(selection.path)
    guard !path.isEmpty else {
      guard !normalizedPath(form.target_path).isEmpty else { return }
      form.target_path = ""
      updateForm(for: "")
      return
    }
    // 同一路径可能挂在多个存储下，值里带了存储身份时也要跟着切。
    if form.target_path == path, selection.storage == nil || selection.storage == form.target_storage {
      return
    }
    form.target_path = path
    if let storage = selection.storage {
      form.target_storage = storage
    }
    updateForm(for: path)
  }

  /// 切换目标存储后重新对齐已选路径：新存储下有同一路径就套用该目录，
  /// 没有就清回「自动」，不留“路径和存储对不上”的中间态。
  func selectTargetStorage(_ reference: String?) {
    let target = normalizedPath(reference).nonEmpty
    guard form.target_storage != target else { return }
    form.target_storage = target
    // 路径为空（多为历史重做）或新存储没有该路径时不会走 updateForm 的目录分支，
    // 这里统一兜一次，保证切到跨存储后链接类方式不会留在表单里。
    defer { clearInvalidCrossStorageTransferType() }
    let path = normalizedPath(form.target_path)
    guard !path.isEmpty else { return }
    // 只有明确匹配到唯一目录才保留路径：切回「自动」后若同一路径挂在多个存储实例下，
    // 保留它会让请求带着歧义路径交给后端决定落点，直接走清理逻辑更安全。
    let stillValid: Bool
    if case .matched = directoryMatch(forPath: path, targetStorage: target) {
      stillValid = true
    } else {
      stillValid = false
    }
    if stillValid {
      updateForm(for: path)
    } else {
      // 路径在新存储下不存在：清掉路径和旧目录派生值，但用户手选的整理方式要留着，
      // 否则请求会变成「只给存储、方式和路径都为空」，由后端自动匹配到别的目录默认值。
      let userChosenTransferType = transferTypeIsUserChosen ? form.transfer_type : nil
      form.target_path = ""
      updateForm(for: "")
      form.target_storage = target
      if let userChosenTransferType {
        form.transfer_type = userChosenTransferType
        transferTypeIsUserChosen = true
      }
    }
  }

  /// 用户在面板里手动选择整理方式：记为手选，之后切换目录或存储都不再覆盖。
  func selectTransferType(_ transferType: String?) {
    let normalized = ReorganizeTransferCapability.normalizedTransferType(transferType)
    form.transfer_type = normalized.isEmpty ? nil : normalized
    transferTypeIsUserChosen = !normalized.isEmpty
  }

  func selectMediaSource(_ selected: MediaSearchSource?) {
    let source = selected ?? MediaSearchSource(videoSource: apiService.settings?.RECOGNIZE_SOURCE) ?? .themoviedb
    applyMediaSource(source, automatic: selected == nil)
  }

  private func applyMediaSource(_ source: MediaSearchSource, automatic: Bool) {
    guard mediaSource != source || usesDefaultSource != automatic else { return }
    usesDefaultSource = automatic
    mediaSource = source
    mediaId = ""
    form.tmdbid = nil
    form.doubanid = nil
    form.bangumiid = nil
    form.anilistid = nil
    form.media_source = source.rawValue
    form.media_id = nil
    form.episode_group = nil
    episodeGroups = []
  }

  func selectMediaType(_ type: String?) {
    form.type_name = type
    if type != "电视剧" {
      form.episode_group = nil
      episodeGroups = []
    }
  }

  func selectManualMedia(_ media: MediaInfo, mediaId: String) {
    self.mediaId = mediaId
    if let typeName = ManualMediaSelection.typeName(for: media) {
      selectMediaType(typeName)
    }
  }

  var episodeGroupQueryKey: String {
    "\(mediaSource.rawValue)|\(form.type_name ?? "")|\(mediaId)"
  }

  var episodeGroupOptions: [PickerOption<String>] {
    [PickerOption(title: "默认剧集组", value: "")]
      + episodeGroups.map {
        PickerOption(
          title: "\($0.name)（\($0.group_count) 季 · \($0.episode_count) 集）",
          value: $0.id
        )
      }
  }

  func loadEpisodeGroups() async {
    let requestedKey = episodeGroupQueryKey
    let normalizedId = mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard mediaSource == .themoviedb,
      form.type_name == "电视剧",
      let tmdbId = Int(normalizedId),
      tmdbId > 0
    else {
      episodeGroups = []
      isEpisodeGroupsLoading = false
      return
    }

    isEpisodeGroupsLoading = true
    do {
      let groups = try await apiService.fetchEpisodeGroups(tmdbId: tmdbId)
      guard requestedKey == episodeGroupQueryKey else { return }
      episodeGroups = groups
    } catch {
      guard requestedKey == episodeGroupQueryKey else { return }
      episodeGroups = []
    }
    if requestedKey == episodeGroupQueryKey {
      isEpisodeGroupsLoading = false
    }
  }

  func preparedSingleSubmissionForm() -> ReorganizeForm {
    var submittedForm = form
    applyManualIdentity(to: &submittedForm)
    return submittedForm
  }

  func preparedSubmissionForms() -> [ReorganizeForm] {
    if logIds.count > 1 {
      return logIds.map { id in
        var batchForm = form
        batchForm.logid = id
        batchForm.fileitem = nil
        batchForm.fileitems = nil
        applyManualIdentity(to: &batchForm)
        return batchForm
      }
    }
    return [preparedSingleSubmissionForm()]
  }

  private func applyManualIdentity(to target: inout ReorganizeForm) {
    let normalized = mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
    target.reorganize = target.logid > 0 && backendVersion.supportsReading(ReorganizeTransferCapability.redoMinimumVersion)
      ? true : nil
    target.tmdbid = nil
    target.doubanid = nil
    target.bangumiid = nil
    target.anilistid = nil
    if normalized.isEmpty {
      // MoviePilot 的可选媒体身份要求 source/id 成对出现；自动识别时两者都省略。
      target.media_source = nil
      target.media_id = nil
    } else {
      target.media_source = mediaSource.rawValue
      target.media_id = normalized
    }
    if mediaSource != .themoviedb || target.type_name != "电视剧" {
      target.episode_group = nil
    }
  }

  private func updateForm(for newPath: String?) {
    applyFormUpdate(for: newPath)
    clearInvalidCrossStorageTransferType()
  }

  /// 跨存储时链接类方式不可用：把表单里残留的这类值清掉，菜单才不会出现
  /// 「还能选、提交时才被门禁挡住」的中间态。切换存储、切换目录、版本刷新都会调用。
  private func clearInvalidCrossStorageTransferType() {
    guard isCrossStorageTransfer,
      ReorganizeTransferCapability.crossStorageUnsupportedTypes.contains(
        ReorganizeTransferCapability.normalizedTransferType(form.transfer_type))
    else { return }
    form.transfer_type = nil
    transferTypeIsUserChosen = false
  }

  private func applyFormUpdate(for newPath: String?) {
    let path = normalizedPath(newPath)
    guard !path.isEmpty else {
      // 路径为空时, 恢复到`自动`整理条件；只保留历史记录或用户显式传入的目标存储。
      form.target_storage = explicitTargetStorage
      inferredStorage = nil
      transferTypeIsUserChosen = false
      form.transfer_type = nil
      form.scrape = nil
      form.library_type_folder = nil
      form.library_category_folder = nil
      return
    }

    let match = directoryMatch(forPath: path, targetStorage: form.target_storage)
    if case .ambiguous = match {
      // 同一路径挂在多个存储实例下：保留当前存储与整理方式，让用户先选存储，不静默套用其中一条。
      inferredStorage = nil
      return
    }

    guard case .matched(let directory) = match else {
      if let inferredStorage, form.target_storage == inferredStorage.value {
        form.target_storage = explicitTargetStorage
      }
      inferredStorage = nil
      // 自由路径沿用既有方式（与 Web 的 `transfer_type || 'copy'` 一致），只有空值才补 copy。
      if ReorganizeTransferCapability.normalizedTransferType(form.transfer_type).isEmpty {
        form.transfer_type = "copy"
        transferTypeIsUserChosen = false
      }
      form.scrape = false
      form.library_category_folder = false
      form.library_type_folder = false
      return
    }

    applyDirectoryStorage(directory, path: path)
    // 不改目录配置本身。当前后端不支持该目录的整理方式时也不写入表单：
    // 留空会被服务端当成「用目录里的方式」，旧后端会在执行时拒绝 reflink。
    if !transferTypeIsUserChosen {
      let directoryType = ReorganizeTransferCapability.normalizedTransferType(
        directory.transfer_type)
      if directoryType.isEmpty
        || ReorganizeTransferCapability.allows(
          directoryType, backendVersion: backendVersion, crossStorage: isCrossStorageTransfer)
      {
        form.transfer_type = directoryType.isEmpty ? nil : directoryType
      } else {
        // 新目录的默认方式在当前条件下不可用：清掉上一条目录留下的值，
        // 让门禁提示用户重新选，而不是悄悄沿用旧目录的「移动」。
        form.transfer_type = nil
      }
    }
    form.scrape = directory.scraping?.value ?? false
    form.library_category_folder = directory.library_category_folder?.value ?? false
    form.library_type_folder = directory.library_type_folder?.value ?? false
  }

  private func directorySubmissionStorage(_ storage: String?) -> String? {
    // v3.3.0 起按实例匹配，缺省存储要明确指向本地。旧版按配置原值匹配，
    // 给未配置 library_storage 的目录写入 local 反而会把该目录过滤掉，必须留空。
    return backendVersion.supportsReading(ReorganizeTransferCapability.crossStorageMinimumBackendVersion)
      ? directoryStorageIdentity(storage) : storage?.nonEmpty
  }

  private func applyDirectoryStorage(_ directory: TransferDirectoryConf, path: String) {
    let reference = directorySubmissionStorage(directory.library_storage)
    inferredStorage = (path, reference)
    if form.target_storage != reference { form.target_storage = reference }
  }

  private var backendVersion: BackendVersion { apiService.backendVersion }

  /// 目的目录匹配结果。同一路径可能对应多条目录配置，按「不同存储实例数」判断歧义，
  /// 与 Web 的 `ambiguousTargetStorage` 一致：多条配置指向同一实例时不算歧义。
  private enum DirectoryMatch {
    case matched(TransferDirectoryConf)
    case ambiguous
    case none
  }

  private func directoryMatch(
    forPath path: String, targetStorage: String?,
    directories: [TransferDirectoryConf]? = nil, storages: [StorageConf]? = nil
  ) -> DirectoryMatch {
    guard !path.isEmpty else { return .none }
    let candidates = (directories ?? self.directories).filter { normalizedPath($0.library_path) == path }
    guard !candidates.isEmpty else { return .none }
    if let selected = resolvedStorageReference(targetStorage, in: storages) {
      guard
        let matched = candidates.first(where: {
          directoryStorageIdentity($0.library_storage, in: storages) == selected
        })
      else { return .none }
      return .matched(matched)
    }
    let identities = Set(candidates.map { directoryStorageIdentity($0.library_storage, in: storages) })
    guard identities.count == 1 else { return .ambiguous }
    return .matched(candidates[0])
  }

  private var matchedDirectory: TransferDirectoryConf? {
    guard
      case .matched(let directory) = directoryMatch(
        forPath: normalizedPath(form.target_path), targetStorage: form.target_storage)
    else { return nil }
    return directory
  }

  /// 目录配置里非空、且当前版本或当前存储组合不能提交的整理方式。
  private var unavailableDirectoryTransferType: String? {
    unavailableDirectoryTransferType(
      for: form, backendVersion: backendVersion, crossStorage: isCrossStorageTransfer)
  }

  private func unavailableDirectoryTransferType(
    for form: ReorganizeForm,
    backendVersion: BackendVersion,
    crossStorage: Bool
  ) -> String? {
    guard
      case .matched(let directory) = directoryMatch(
        forPath: normalizedPath(form.target_path), targetStorage: form.target_storage)
    else { return nil }
    let directoryType = ReorganizeTransferCapability.normalizedTransferType(directory.transfer_type)
    guard !directoryType.isEmpty,
      !ReorganizeTransferCapability.allows(
        directoryType, backendVersion: backendVersion, crossStorage: crossStorage)
    else { return nil }
    return directoryType
  }

  private func transferTypeGateMessage(
    for form: ReorganizeForm,
    backendVersion: BackendVersion,
    crossStorage: Bool
  ) -> String? {
    let explicit = ReorganizeTransferCapability.normalizedTransferType(form.transfer_type)
    if !explicit.isEmpty,
      !ReorganizeTransferCapability.allows(
        explicit, backendVersion: backendVersion, crossStorage: crossStorage)
    {
      return unsupportedTransferTypeMessage(for: explicit, crossStorage: crossStorage)
    }
    if explicit.isEmpty,
      let directoryType = unavailableDirectoryTransferType(
        for: form, backendVersion: backendVersion, crossStorage: crossStorage)
    {
      let title = ReorganizeTransferCapability.title(for: directoryType)
      if crossStorage,
        ReorganizeTransferCapability.crossStorageUnsupportedTypes.contains(directoryType)
      {
        return "该目录的整理方式是「\(title)」，源文件与目标存储不在同一存储，不能用这种方式。请改选复制或移动。"
      }
      return "该目录的整理方式是「\(title)」，当前后端不支持。请改选其他整理方式。"
    }
    return nil
  }

  /// 区分「后端版本不支持」和「跨存储不能用」两种原因，用户才知道该改版本还是改方式。
  private func unsupportedTransferTypeMessage(
    for transferType: String,
    crossStorage: Bool
  ) -> String {
    let title = ReorganizeTransferCapability.title(for: transferType)
    if crossStorage,
      ReorganizeTransferCapability.crossStorageUnsupportedTypes.contains(transferType)
    {
      return "源文件与目标存储不在同一存储，不能用「\(title)」，请改选复制或移动。"
    }
    return "当前后端不支持整理方式「\(title)」，请改选其他方式。"
  }

  /// 版本变为支持目录里的整理方式时，只补写仍为空的表单。不重跑 `updateForm`，以免覆盖刮削和目录开关。
  private func reapplySupportedDirectoryTransferType(backendVersion: BackendVersion) {
    let previous = observedBackendVersion
    observedBackendVersion = backendVersion
    guard let previous, previous.readable != backendVersion.readable,
      ReorganizeTransferCapability.normalizedTransferType(form.transfer_type).isEmpty
    else { return }
    let crossStorage = crossStorageTransfer(
      targetPath: form.target_path, targetStorage: form.target_storage,
      backendVersion: backendVersion)
    guard let directoryType = unavailableDirectoryTransferType(
        for: form, backendVersion: previous, crossStorage: crossStorage),
      ReorganizeTransferCapability.allows(
        directoryType, backendVersion: backendVersion, crossStorage: crossStorage)
    else { return }
    form.transfer_type = directoryType
    transferTypeIsUserChosen = false
  }

  private func syncTransferTypeGateFeedback(
    form: ReorganizeForm,
    backendVersion: BackendVersion,
    crossStorage: Bool
  ) {
    let message = transferTypeGateMessage(
      for: form,
      backendVersion: backendVersion,
      crossStorage: crossStorage
    )
    if let previous = presentedTransferTypeGateMessage,
      errorMessage == previous,
      message != previous
    {
      errorMessage = nil
    }
    presentedTransferTypeGateMessage = message
  }

  private func blockedTransferTypeMessage() -> String? {
    guard let message = transferTypeGateMessage else { return nil }
    presentTransferTypeGateMessage(message)
    return message
  }

  private func presentTransferTypeGateMessage(_ message: String) {
    presentedTransferTypeGateMessage = message
    errorMessage = message
  }

  /// 根据表单状态更新“指定集数”输入框的禁用状态
  private func updateEpisodeDetailDisabledState() {
    // 如果指定了剧集格式，则应允许用户输入指定的集数
    if let format = form.episode_format, !format.isEmpty {
      isEpisodeDetailDisabled = false
      return
    }
    // 如果是从历史记录模式进入，意味着没有实体文件，应允许用户手动指定
    if isFromHistory {
      isEpisodeDetailDisabled = false
      return
    }
    // 对于文件整理模式，如果是文件夹类型，则禁用此功能
    isEpisodeDetailDisabled = (form.fileitem?.type == "dir")
  }
}

private extension String {
  var nonEmpty: String? {
    isEmpty ? nil : self
  }
}
