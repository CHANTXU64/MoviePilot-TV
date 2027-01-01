import SwiftUI

struct DownloadTaskSettingsSheet: View {
  @Environment(\.dismiss) private var dismiss
  @StateObject private var model: DownloadTaskSettingsViewModel
  @FocusState private var focus: Field?
  @FocusState private var isReturnFocused: Bool
  @State private var showFailureDetails = false
  @State private var confirmedWrite: Task<Bool, Never>?

  init(target: DownloadTaskTarget, api: APIService) {
    _model = StateObject(wrappedValue: DownloadTaskSettingsViewModel(target: target, api: api))
  }

  private enum Field: CaseIterable {
    case download, upload, ratio, time, path, category, tags, trackers
    case mediaCategory, rename, preview

    func help(for target: DownloadTaskTarget) -> String {
      switch self {
      case .download, .upload: "单位为 KB/s，0 表示不限速。留空保留原值。"
      case .time:
        target.isQBittorrent ? "-1 不限，-2 跟随全局。单改时限会重置分享率和空闲时限。" : "空闲做种的分钟数，0 表示不限时。"
      case .ratio:
        target.isQBittorrent ? "-1 不限，-2 跟随全局。单改分享率会取消做种时限和空闲时限。" : "达到指定分享率后停止做种，0 表示不限。"
      case .path: "修改保存路径可能移动已下载的文件。"
      case .category: "留空保留原值。更改分类可能移动文件。"
      case .tags: "追加新标签，多个标签用逗号分隔。"
      case .trackers: "追加 HTTP、HTTPS 或 UDP 地址，多个地址用空格分隔。"
      case .mediaCategory: "仅用于归类源文件，留空按识别结果归类。"
      case .rename: "归类时同时修改根目录名，可先查看新名称。"
      case .preview: "先核对新旧路径，确认后才会移动文件。"
      }
    }
  }

  private var fields: [Field] {
    Field.allCases.filter {
      switch $0 {
      case .ratio, .time, .trackers: model.target.supportsSeeding
      case .category: model.target.supportsCategory
      case .rename: model.target.isQBittorrent
      default: true
      }
    }
  }

  var body: some View {
    settings
      .task { await model.loadDirectories() }
      .onDisappear { model.cancelClassificationPreview() }
      .sheet(item: Binding(
        get: { model.confirmation },
        set: { if $0 == nil { model.cancelConfirmation() } }
      ), onDismiss: finishConfirmation) { action in
        preview(action)
      }
      .sheet(isPresented: $showFailureDetails) {
        ReadingSheet(title: "操作提示", blocks: [ReadingBlock(model.message ?? "")])
      }
      .cancelOnExternalNavigation()
  }

  private func finishConfirmation() {
    guard let write = confirmedWrite else { return }
    confirmedWrite = nil
    Task { if await write.value { dismiss() } }
  }

  @ViewBuilder private var feedback: some View {
    if let message = model.message {
      SheetMessageBlock(message: message)
      if message.count > 32 || message.contains("\n") {
        Button("查看完整提示") { showFailureDetails = true }
      }
    }
  }

  private var settings: some View {
    SheetSettingsPanel(fields: fields, focusedField: $focus, helpText: focus?.help(for: model.target)) {
      Text("下载任务设置").font(.headline)
      Text(model.target.client.name).font(.caption).foregroundStyle(.secondary)
      Text(model.target.title).font(.callout).lineLimit(4).padding(.top, 12)
    } actions: {
      VStack(spacing: 18) {
        feedback
        if let error = model.directoryError {
          SheetMessageBlock(message: error, retry: { Task { await model.loadDirectories() } })
        }
        SheetActionButton(title: "保存设置", systemImage: AppSymbol.save, loadingTitle: "正在保存",
          isLoading: model.isWriting, isDisabled: model.isPreviewing, closesSheet: model.mustClose) {
          Task { if await model.save() { dismiss() } }
        }
      }
    } row: { field in
      row(field).disabled(model.mustClose || model.isWriting || (model.isPreviewing && field != .preview))
    }
  }

  @ViewBuilder private func row(_ field: Field) -> some View {
    switch field {
    case .download:
      SheetInlineTextField(title: "下载限速 (KB/s)", text: $model.draft.download, keyboardType: .decimalPad)
    case .upload:
      SheetInlineTextField(title: "上传限速 (KB/s)", text: $model.draft.upload, keyboardType: .decimalPad)
    case .ratio:
      SheetInlineTextField(title: "分享率上限", text: $model.draft.ratio, keyboardType: .numbersAndPunctuation)
    case .time:
      SheetInlineTextField(title: model.target.seedingTimeTitle + "（分钟）", text: $model.draft.time, keyboardType: .numbersAndPunctuation)
    case .path:
      SheetPicker(title: "保存路径", selection: $model.draft.path, options: model.paths,
        unavailableMessage: model.isLoadingDirectories ? "正在加载…" : nil)
    case .category:
      SheetInlineTextField(title: "任务分类", text: $model.draft.category)
    case .tags:
      SheetInlineTextField(title: "添加标签", text: $model.draft.tags)
    case .trackers:
      SheetInlineTextField(title: "添加 Tracker", text: $model.draft.trackers, keyboardType: .URL)
    case .mediaCategory:
      VStack(alignment: .leading, spacing: 12) {
        Text("归类源文件").font(.caption).foregroundStyle(.secondary)
        SheetInlineTextField(title: "媒体分类（可选）", text: $model.mediaCategory)
      }
      .padding(.top, 12)
    case .rename:
      Toggle("归类时重命名根目录", isOn: $model.rename)
    case .preview:
      SheetActionButton(title: "预览归类", loadingTitle: "正在预览", isLoading: model.isPreviewing) {
        model.startClassificationPreview()
      }
    }
  }

  private func preview(_ action: DownloadTaskSettingsViewModel.Confirmation) -> some View {
    var blocks: [ReadingBlock] = [
      .field("下载器", model.target.client.name), .field("任务", model.target.title)
    ]
    let title: String
    let confirmTitle: String?
    switch action {
    case .save(let patch):
      title = "确认下载任务变更"
      confirmTitle = "保存设置"
      if let speed = patch.download_limit { blocks.append(.field("下载限速", speed == 0 ? "不限速" : "\(speed) KB/s")) }
      if let speed = patch.upload_limit { blocks.append(.field("上传限速", speed == 0 ? "不限速" : "\(speed) KB/s")) }
      blocks += model.target.seedingConfirmation(for: patch)
      if let category = patch.category { blocks.append(.field("分类", category)) }
      if let tags = patch.tags { blocks.append(.field("追加标签", tags.joined(separator: "、"))) }
      if let trackers = patch.trackers { blocks.append(.field("Tracker", "追加 \(trackers.count) 个地址")) }
      if let path = patch.save_path { blocks.append(.field("保存到", path)) }
      if patch.category != nil || patch.save_path != nil {
        blocks.append(ReadingBlock("下载器可能移动已下载的文件。"))
      }
    case .classify(let plan, _):
      title = "归类预览"
      confirmTitle = plan.confirmationTitle
      if let name = plan.title { blocks.append(.field("识别结果", name)) }
      if let category = plan.category { blocks.append(.field("媒体分类", category)) }
      blocks.append(.field("当前位置", plan.current_save_path))
      blocks.append(.field("目标位置", plan.target_save_path))
      if plan.rename_required, let from = plan.current_root_name, let to = plan.proposed_root_name {
        blocks.append(.field("重命名", "\(from) → \(to)"))
      }
      if !plan.changed { blocks.append(ReadingBlock("已在目标位置，无需修改。")) }
    }
    return ReadingSheet(title: title, blocks: blocks, focusesBodyByDefault: false) {
      VStack(spacing: 20) {
        Button(action: model.cancelConfirmation) {
          Text("返回修改").frame(maxWidth: .infinity)
        }
        .focused($isReturnFocused)
        if let confirmTitle {
          Button {
            guard confirmedWrite == nil else { return }
            confirmedWrite = Task { await model.confirm() }
          } label: {
            Text(confirmTitle).frame(maxWidth: .infinity)
          }
        }
      }
      .applySheetStyles()
    }
    .defaultFocus($isReturnFocused, true)
    .cancelOnExternalNavigation()
  }
}

extension DownloadClassification {
  var confirmationTitle: String? {
    guard changed else { return nil }
    if !rename_required { return "移动文件" }
    return current_save_path == target_save_path ? "重命名目录" : "移动并重命名"
  }
}

extension DownloadTaskTarget {
  var seedingTimeTitle: String { isQBittorrent ? "做种时限" : "空闲做种时限" }

  /// 确认页按下载器实际生效的限制展示，请求仍只发送用户改动的值。
  func seedingConfirmation(for patch: DownloadTaskPatch) -> [ReadingBlock] {
    guard supportsSeeding, patch.ratio_limit != nil || patch.seeding_time_limit != nil else { return [] }
    var blocks: [ReadingBlock] = []
    let effective = patch.effectiveSeeding(isQBittorrent: isQBittorrent)
    if isQBittorrent, let minutes = effective.time, let ratio = effective.ratio {
      blocks.append(.field("分享率", ratio == -2 ? "跟随全局设置" : ratio == -1 ? "不限" : String(ratio)))
      blocks.append(.field(seedingTimeTitle, minutes == -2 ? "跟随全局设置" : minutes == -1 ? "不限" : "\(minutes) 分钟"))
      blocks.append(ReadingBlock("qBittorrent 会同时更新以上两项，并取消空闲做种时限。"))
    } else {
      if let ratio = patch.ratio_limit { blocks.append(.field("分享率", ratio == 0 ? "不限" : String(ratio))) }
      if let minutes = patch.seeding_time_limit {
        blocks.append(.field("空闲时限", minutes == 0 ? "不限" : "\(minutes) 分钟"))
      }
    }
    return blocks
  }
}
