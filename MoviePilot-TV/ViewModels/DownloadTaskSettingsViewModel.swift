import Combine
import Foundation

@MainActor
final class DownloadTaskSettingsViewModel: ObservableObject {
  nonisolated deinit {}

  let target: DownloadTaskTarget
  private let api: APIService
  private let session: APIServiceSessionSnapshot
  private var baseline: DownloadTaskDraft
  @Published var draft: DownloadTaskDraft {
    didSet {
      if validationMessage != nil { _ = validatedPatch() }
    }
  }
  @Published var mediaCategory = ""
  @Published var rename = false
  @Published private(set) var directories: [PickerOption<String>] = []
  @Published private(set) var directoryError: String?
  @Published private(set) var isLoadingDirectories = false
  @Published private var validationMessage: String?
  @Published private var resultMessage: String?
  var message: String? { validationMessage ?? resultMessage }
  @Published private var previewTask: Task<Void, Never>?
  @Published private(set) var isWriting = false
  var isPreviewing: Bool { previewTask != nil }
  var busy: Bool { isWriting || isPreviewing }
  private var hasClassificationOptions: Bool {
    MediaIdentifier.normalizedString(mediaCategory) != nil || (target.isQBittorrent && rename)
  }
  @Published private(set) var mustClose = false
  @Published private(set) var confirmation: Confirmation?

  enum Confirmation: Identifiable {
    case save(DownloadTaskPatch)
    case classify(DownloadClassification, DownloadClassificationRequest)

    var id: String {
      switch self {
      case .save: "save"
      case .classify: "classify"
      }
    }
  }

  init(target: DownloadTaskTarget, api: APIService) {
    self.target = target
    self.api = api
    session = api.sessionSnapshot()
    baseline = DownloadTaskDraft(target.initial)
    draft = DownloadTaskDraft(target.initial)
  }

  var paths: [PickerOption<String>] {
    var choices = directories
    if baseline.path.isEmpty || !choices.contains(where: { $0.value == baseline.path }) {
      choices.insert(PickerOption(title: baseline.path.isEmpty ? "保持原位置" : baseline.path, value: baseline.path), at: 0)
    }
    return choices
  }

  func loadDirectories() async {
    guard !isLoadingDirectories, api.isSessionUnchanged(from: session) else { return }
    isLoadingDirectories = true
    defer { isLoadingDirectories = false }
    do {
      let values = try await api.fetchDownloadDirectories()
      guard api.isSessionUnchanged(from: session), !Task.isCancelled else { return }
      directories = DownloadDirectory.choices(values, for: .download)
      directoryError = nil
    } catch {
      guard api.isSessionUnchanged(from: session), !Task.isCancelled else { return }
      directoryError = "目录加载失败，其他设置仍可修改。"
    }
  }

  private func validatedPatch() -> DownloadTaskPatch? {
    do {
      let patch = try draft.patch(for: target, baseline: baseline)
      validationMessage = nil
      return patch
    } catch {
      validationMessage = error.localizedDescription
      return nil
    }
  }

  /// 普通设置直接提交。路径、任务分类可能移动文件，qB 的做种设置会连带修改其他限制。
  func save() async -> Bool {
    guard !busy, !mustClose, confirmation == nil, api.isSessionUnchanged(from: session),
      let patch = validatedPatch() else { return false }
    resultMessage = nil
    guard !patch.operations.isEmpty else {
      validationMessage = hasClassificationOptions ? "请点「预览归类」查看文件将移到哪里。" : "没有需要保存的修改。"
      return false
    }
    if patch.save_path != nil || patch.category != nil
      || (target.isQBittorrent && (patch.ratio_limit != nil || patch.seeding_time_limit != nil)) {
      confirmation = .save(patch)
      return false
    }
    return await execute(.save(patch))
  }

  @discardableResult
  func startClassificationPreview() -> Task<Void, Never>? {
    guard !busy, !mustClose, confirmation == nil, api.isSessionUnchanged(from: session),
      let patch = validatedPatch() else { return nil }
    resultMessage = nil
    guard patch.operations.isEmpty else {
      validationMessage = "请先保存或撤销任务设置的修改，再预览归类。"
      return nil
    }
    let request = DownloadClassificationRequest(
      client: target.client.name, category: mediaCategory, rename: target.isQBittorrent && rename)
    let task = Task { [weak self, api, target, session] in
      defer { if !Task.isCancelled { self?.previewTask = nil } }
      do {
        try Task.checkCancellation()
        let preview = try await api.classifyDownloadTask(target, request: request)
        guard !Task.isCancelled, api.isSessionUnchanged(from: session) else { return }
        self?.confirmation = .classify(preview, DownloadClassificationRequest(
          client: request.downloader, category: request.media_category ?? "", rename: request.smart_rename, preview: preview))
      } catch {
        guard !Task.isCancelled, api.isSessionUnchanged(from: session) else { return }
        self?.resultMessage = Self.failureMessage(error, sent: false, fallback: "无法预览归类。")
      }
    }
    previewTask = task
    return task
  }

  func cancelClassificationPreview() {
    previewTask?.cancel()
    previewTask = nil
  }

  func cancelConfirmation() { confirmation = nil }

  /// 先取走用户看到的变更，再异步核实并提交。分类的路径和根目录也由后端按预览快照复核。
  func confirm() async -> Bool {
    guard !busy, !mustClose, let action = confirmation else { return false }
    confirmation = nil
    return await execute(action)
  }

  private func execute(_ action: Confirmation) async -> Bool {
    isWriting = true
    defer { isWriting = false }
    guard api.isSessionUnchanged(from: session) else { return false }
    var sent = false
    do {
      return try await api.withDownloadTask(target) { current in
        try api.validateSessionSnapshot(session)
        switch action {
        case .save(let patch):
          if let path = patch.save_path {
            guard directories.contains(where: { $0.value == path }),
              (current.save_path ?? "") == baseline.path else {
              throw APIError.requestRejected("保存路径已变化，请关闭后重新选择。")
            }
          }
          sent = true
          let receipt = try await api.updateDownloadTask(target, patch: patch)
          guard api.isSessionUnchanged(from: session) else { return false }
          let accepted = Set(receipt.results.filter(\.success).map(\.operation))
          draft.accept(accepted, patch: patch, isQBittorrent: target.isQBittorrent, baseline: &baseline)
          let failed = receipt.results.filter { !$0.success }
          if failed.isEmpty && !hasClassificationOptions { return true }
          var pathWarning = ""
          let pathSaved = accepted.contains("save_path")
          if pathSaved || accepted.contains("category") {
            // 分类可能自动移动文件。手选路径保存失败时只更新实际位置，保留用户的选择。
            let refreshed = try? await api.fetchDownloading(clientName: target.client.name)
            guard api.isSessionUnchanged(from: session) else { return false }
            if let refreshed, let values = try? target.verify(refreshed, access: api.accessPolicy),
              let path = values.save_path, !path.isEmpty, !pathSaved || path != current.save_path {
              baseline.path = path
              if patch.save_path == nil || pathSaved { draft.path = path }
            } else {
              pathWarning = " 保存位置尚未核实，请刷新任务后再改路径。"
            }
          }
          if failed.isEmpty {
            resultMessage = "任务设置已保存。请点「预览归类」核对文件位置。" + pathWarning
            return false
          }
          let reason = failed.map { result in
            let name = Self.operationName(result.operation)
            return result.operation == "trackers" ? "Tracker 添加失败。" :
              APIError.safeBusinessMessage(result.message) ?? "\(name)修改失败。"
          }.joined(separator: " ")
          resultMessage = accepted.isEmpty ? reason : "部分设置已保存。\(reason)\(pathWarning)"
          return false
        case .classify(let plan, let request):
          guard plan.changed else { return false }
          sent = true
          _ = try await api.classifyDownloadTask(target, request: request)
          return api.isSessionUnchanged(from: session)
        }
      }
    } catch is CancellationError where !sent {
      return false
    } catch {
      guard api.isSessionUnchanged(from: session) else { return false }
      let failure = APIError.WriteFailure(error)
      mustClose = sent && failure == .unknown
      let reason = Self.failureMessage(error, sent: sent, fallback: "无法修改下载任务。")
      if sent, case .classify(let plan, _) = action, plan.rename_required,
        failure == .businessFailure || failure == .unknown {
        // 重命名先于移动执行，业务失败也可能只回滚了一部分。
        resultMessage = "请先在下载器核对目录名称和保存位置。\n" + reason
      } else {
        resultMessage = reason
      }
      return false
    }
  }

  private static func failureMessage(_ error: Error, sent: Bool, fallback: String) -> String {
    switch error {
    case APIError.requestRejected(let reason): return reason
    case APIError.serverMessage(let reason): return APIError.safeBusinessMessage(reason) ?? fallback
    default:
      return sent ? APIError.failureText(error, fallback: fallback) : APIError.readFailureText(error, fallback: fallback)
    }
  }

  static func operationName(_ key: String) -> String {
    switch key {
    case "tags": "标签"
    case "trackers": "Tracker"
    case "limits": "限速与做种"
    case "category": "分类"
    case "save_path": "保存路径"
    default: "任务"
    }
  }
}
