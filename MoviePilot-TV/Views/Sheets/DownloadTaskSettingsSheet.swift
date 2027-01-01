import SwiftUI

struct DownloadTaskSettingsSheet: View {
  @Environment(\.dismiss) private var dismiss
  @StateObject private var model: DownloadTaskSettingsViewModel
  @FocusState private var focus: Field?
  @FocusState private var isReturnFocused: Bool
  @State private var showFailureDetails = false

  init(target: DownloadTaskTarget, api: APIService) {
    _model = StateObject(wrappedValue: DownloadTaskSettingsViewModel(target: target, api: api))
  }

  private enum Field: CaseIterable {
    case download, upload, ratio, time, path, category, tags, trackers

    func help(for target: DownloadTaskTarget) -> String {
      switch self {
      case .download, .upload: "单位为 KB/s，0 表示不限速。留空保留原值。"
      case .time:
        target.isQBittorrent ? "-1 不限，-2 跟随全局。单改时限会重置分享率和空闲时限。" : "空闲做种的分钟数，0 表示不限时。"
      case .ratio:
        target.isQBittorrent ? "-1 不限，-2 跟随全局。单改分享率会取消做种时限和空闲时限。" : "达到指定分享率后停止做种，0 表示不限。"
      case .path: "修改保存路径可能移动已下载的文件。"
      case .category: "更改 qBittorrent 分类可能触发文件移动。"
      case .tags: "追加新标签，多个标签用逗号分隔。"
      case .trackers: "追加 HTTP、HTTPS 或 UDP 地址，多个地址用空格分隔。"
      }
    }
  }

  private var fields: [Field] {
    Field.allCases.filter {
      switch $0 {
      case .ratio, .time, .trackers: model.target.supportsSeeding
      case .category: model.target.supportsCategory
      default: true
      }
    }
  }

  var body: some View {
    Group {
      if let action = model.confirmation {
        preview(action)
      } else if model.classifying {
        classificationOptions
      } else {
        settings
      }
    }
    .task { await model.loadDirectories() }
    .sheet(isPresented: $showFailureDetails) {
      ReadingSheet(title: "操作提示", blocks: [ReadingBlock(model.message ?? "")])
    }
    .cancelOnExternalNavigation()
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
          isLoading: model.busy, closesSheet: model.mustClose) { model.prepareSave() }
        Button("归类源文件") { model.setClassifying(true) }
          .disabled(model.busy || model.mustClose)
      }
    } row: { field in
      row(field).disabled(model.busy || model.mustClose)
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
    }
  }

  private var classificationOptions: some View {
    SheetCompactPanel {
      VStack(alignment: .leading, spacing: 20) {
        Text("归类源文件").font(.headline)
        Text(model.target.title).lineLimit(3)
        Text("按识别结果调整下载目录。先查看路径，确认后才会移动文件。")
          .font(.caption).foregroundStyle(.secondary)
        SheetInlineTextField(title: "媒体分类（可选）", text: $model.mediaCategory)
          .disabled(model.busy || model.mustClose)
        if model.target.isQBittorrent {
          Toggle("同时智能重命名根目录", isOn: $model.rename)
            .disabled(model.busy || model.mustClose)
        }
        feedback
        SheetActionButton(title: "预览归类", loadingTitle: "正在处理", isLoading: model.busy,
          closesSheet: model.mustClose) { model.startClassificationPreview() }
        Button("返回设置", action: returnToSettings).disabled(model.isWriting || model.mustClose)
      }
    }
    .onExitCommand(perform: returnToSettings)
    .onDisappear { model.cancelClassificationPreview() }
  }

  private func returnToSettings() {
    if model.mustClose { dismiss() }
    else { model.setClassifying(false) }
  }

  private func preview(_ action: DownloadTaskSettingsViewModel.Confirmation) -> some View {
    var blocks: [ReadingBlock] = [
      .field("下载器", model.target.client.name), .field("任务", model.target.title)
    ]
    let title: String
    let canConfirm: Bool
    switch action {
    case .save(let patch):
      title = "确认保存设置"
      canConfirm = true
      if let speed = patch.download_limit { blocks.append(.field("下载限速", speed == 0 ? "不限速" : "\(speed) KB/s")) }
      if let speed = patch.upload_limit { blocks.append(.field("上传限速", speed == 0 ? "不限速" : "\(speed) KB/s")) }
      blocks += model.target.seedingConfirmation(for: patch)
      if let category = patch.category { blocks.append(.field("分类", category)) }
      if let tags = patch.tags { blocks.append(.field("追加标签", tags.joined(separator: "、"))) }
      if let trackers = patch.trackers { blocks.append(.field("追加 Tracker", "\(trackers.count) 个地址")) }
      if let path = patch.save_path { blocks.append(.field("保存到", path)) }
      if patch.category != nil || patch.save_path != nil {
        blocks.append(ReadingBlock("下载器可能移动已下载的文件。"))
      }
    case .classify(let plan, _):
      title = "归类预览"
      canConfirm = plan.changed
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
        Button("返回修改") { model.cancelConfirmation() }
          .focused($isReturnFocused)
        if canConfirm {
          Button("确认执行") {
            Task { if await model.confirm() { dismiss() } }
          }
        }
      }
      .applySheetStyles()
    }
    .defaultFocus($isReturnFocused, true)
    .onExitCommand { model.cancelConfirmation() }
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
        blocks.append(.field(seedingTimeTitle, minutes == 0 ? "不限" : "\(minutes) 分钟"))
      }
    }
    return blocks
  }
}
