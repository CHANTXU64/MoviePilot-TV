import SwiftUI

nonisolated func manualTransferPreviewFileName(from path: String?) -> String? {
  guard let path else { return nil }
  let normalized = path
    .replacingOccurrences(of: "\\", with: "/")
    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  return normalized.split(separator: "/").last.map(String.init)
}

/// 文件所在的目录，按原样保留分隔符；路径里没有目录时返回 nil。
nonisolated func manualTransferPreviewDirectory(from path: String?) -> String? {
  let separators = CharacterSet(charactersIn: "/\\")
  guard var path = path?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
  while path.count > 1, path.unicodeScalars.last.map(separators.contains) == true { path.removeLast() }
  guard let slash = path.rangeOfCharacter(from: separators, options: .backwards),
    slash.upperBound < path.endIndex else { return nil }
  return slash.lowerBound == path.startIndex ? String(path[slash]) : String(path[..<slash.lowerBound])
}

/// 重新整理面板：一打开就是三栏大面板，和编辑订阅一致。
///
/// 左栏是要整理的记录（单条是文件名、识别结果和整理状态；多条是记录数量与成功失败数），
/// 中间是当前项说明，底部是「开始整理」「预览整理结果」。右边设置不分组、平铺两列。
/// 设置顺序与 Web 整理对话框一致，见 `ReorganizeSettingField`。
struct ReorganizeSheet: View {
  @Environment(\.dismiss) var dismiss
  let records: [TransferHistory]

  @StateObject private var viewModel: ReorganizeViewModel
  @StateObject private var sources: MediaSourceOptionsModel
  @State private var showPreview = false
  @State private var confirmedSubmission: Task<Bool, Never>?
  @FocusState private var focusedField: ReorganizeSettingField?
  @FocusState private var isStartFocused: Bool
  @FocusState private var isReturnFocused: Bool

  init(
    apiService: APIService,
    records: [TransferHistory],
    fileItem: FileItem? = nil,
    targetStorage: String? = nil,
    sourceSession: APIServiceSessionSnapshot,
    validateBeforeSubmit: @escaping () async throws -> String?,
    onHistoryChanged: @escaping () -> Void
  ) {
    self.records = records
    _sources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: apiService))
    _viewModel = StateObject(
      wrappedValue: ReorganizeViewModel(
        logIds: records.map(\.id),
        fileItem: fileItem,
        targetStorage: targetStorage,
        sourceStorages: records.map(\.redoSourceStorage),
        records: records,
        validateBeforeSubmit: validateBeforeSubmit,
        onHistoryChanged: onHistoryChanged,
        sourceSession: sourceSession, apiService: apiService
      )
    )
  }

  var body: some View {
    Group {
      if viewModel.showsReport && !viewModel.isSubmitting {
        report
      } else {
        settings
      }
    }
    .sheet(isPresented: Binding(
      get: { viewModel.confirmation != nil },
      set: { if !$0 { viewModel.cancelConfirmation() } }
    ), onDismiss: finishConfirmation) {
      if let forms = viewModel.confirmation { confirmation(forms) }
    }
    .task { await viewModel.loadConfig() }
    .task(id: viewModel.targetQuery) { await viewModel.loadMatchedTarget() }
    .task { await sources.load() }
    .cancelOnExternalNavigation()
  }

  private func finishConfirmation() {
    guard let submission = confirmedSubmission else { return }
    confirmedSubmission = nil
    Task { if await submission.value { dismiss() } }
  }

  static func confirmationBlocks(
    forms: [ReorganizeForm], records: [TransferHistory], sourceTitle: String, showsRules: Bool,
    storageTitle: (String) -> String = { $0 }, matchDescription: String? = nil
  ) -> [ReadingBlock] {
    guard let form = forms.first else { return [] }
    let cleanup = form.reorganize == true ? "会" : "可能会"
    var blocks = [ReadingBlock("MoviePilot \(cleanup)在入队前清理命中的旧整理记录。")]
    if form.reorganize == true {
      blocks.append(ReadingBlock("同一源文件的其他整理记录及其目标文件也可能被删除，范围不限于下方列出的路径。"))
    }
    if records.contains(where: { $0.redoCleanupPath != nil }) {
      blocks.append(ReadingBlock("即使改选新目录，MoviePilot 也可能在入队前删除旧目标文件，包括上次拒绝覆盖的同名文件。入队失败也不会恢复已删除的文件。"))
    }
    blocks.append(.field("目的存储", form.target_storage.map(storageTitle) ?? "自动"))
    blocks.append(.field("目的目录", form.target_path.isEmpty ? "自动匹配" : form.target_path))
    if form.target_path.isEmpty, let matchDescription {
      blocks.append(.field("匹配结果", matchDescription))
    }
    blocks.append(.field("整理方式", ReorganizeTransferCapability.title(for: form.transfer_type ?? "")))
    if form.from_history {
      blocks.append(ReadingBlock("按每条历史记录复用识别信息。"))
    } else if let id = form.media_id {
      blocks.append(.field("媒体 ID", "\(sourceTitle) · \(id)"))
    }
    for record in records {
      blocks.append(.divider)
      let source = record.redoSourcePath ?? record.title ?? "未知文件"
      blocks.append(.field("来源", "#\(record.id) [\(record.redoSourceStorage.map(storageTitle) ?? "未知存储")] \(source)"))
      if let oldPath = record.redoCleanupPath {
        let storage = record.redoDestinationStorage.map(storageTitle) ?? "未知存储"
        blocks.append(.field("可能删除", "[\(storage)] \(oldPath)"))
      }
      if form.from_history, showsRules { blocks += record.episodeRuleBlocks }
    }
    return blocks
  }

  private func confirmation(_ forms: [ReorganizeForm]) -> some View {
    let blocks = Self.confirmationBlocks(forms: forms, records: records,
      sourceTitle: sources.title(for: viewModel.mediaSource), showsRules: viewModel.supportsHistoryRules,
      storageTitle: viewModel.storageTitle(for:), matchDescription: viewModel.matchDescription)
    return ReadingSheet(title: "重新整理 \(forms.count) 条记录", blocks: blocks, focusesBodyByDefault: false) {
      VStack(spacing: 20) {
        Button(action: viewModel.cancelConfirmation) {
          Text("返回修改").frame(maxWidth: .infinity)
        }
        .focused($isReturnFocused)
        Button(role: .destructive) {
          guard confirmedSubmission == nil else { return }
          confirmedSubmission = Task {
            guard viewModel.confirmation == forms else { return false }
            return await viewModel.submit(background: true)
          }
        } label: {
          Text("重新整理").frame(maxWidth: .infinity)
        }
      }
      .applySheetStyles()
    }
    .defaultFocus($isReturnFocused, true)
    .cancelOnExternalNavigation()
  }

  private var report: some View {
    var blocks = [ReadingBlock]()
    if let error = viewModel.errorMessage { blocks.append(ReadingBlock(error)) }
    if viewModel.isFromHistory, viewModel.needsRefresh,
      viewModel.unconfirmed || viewModel.results.contains(where: { !$0.receipt.fullyQueued }) {
      blocks.append(ReadingBlock("旧记录或旧目标可能已经清理，请先核对整理历史和文件。"))
    }
    for (id, receipt) in viewModel.results {
      if !blocks.isEmpty { blocks.append(.divider) }
      if receipt.items.isEmpty {
        blocks.append(.field("记录 \(id)", receipt.success ? "已加入队列" : receipt.message ?? "提交失败"))
      }
      for item in receipt.items {
        blocks.append(.field("记录 \(id)", item.state.label))
        if let source = item.source { blocks.append(.field("源文件", source)) }
        if let target = item.target ?? item.target_dir { blocks.append(.field("目标位置", target)) }
        if item.overwrite_skipped == true { blocks.append(ReadingBlock("按覆盖规则跳过已有文件。")) }
        if let message = item.message { blocks.append(ReadingBlock(message)) }
        if let stage = item.failure_stage { blocks.append(.field("失败阶段", stage)) }
        if let action = item.recovery_action { blocks.append(.field("处理建议", action)) }
      }
    }
    return ReadingSheet(title: "整理提交结果", blocks: blocks, focusesBodyByDefault: false) {
      Button(viewModel.needsRefresh ? "完成" : "返回修改", action: finishReport)
        .focused($isReturnFocused)
        .applySheetStyles()
    }
    .defaultFocus($isReturnFocused, true)
    .onExitCommand(perform: finishReport)
  }

  private func finishReport() {
    if viewModel.needsRefresh {
      dismiss()
    } else {
      viewModel.closeReport()
    }
  }

  private var settings: some View {
    // 不单独显示加载页：系统 sheet 换尺寸没有动画，加载页和面板来回切会闪。
    // 一打开就是最终尺寸的面板，加载中只让主按钮显示「加载中」。
    SheetSettingsPanel(
      fields: visibleFields,
      focusedField: $focusedField,
      helpText: helpText
    ) {
      header
    } actions: {
      actions
    } row: { field in
      row(field).disabled(viewModel.isSubmitting)
    }
    .sheet(isPresented: $showPreview) {
      if let preview = viewModel.previewData {
        ReorganizePreviewSheet(preview: preview)
      }
    }
    .alert(
      "操作未执行",
      isPresented: Binding(
        get: { viewModel.mutationRetryMessage != nil },
        set: { if !$0 { viewModel.mutationRetryMessage = nil } }
      ),
      actions: {
        Button("好") {
          viewModel.mutationRetryMessage = nil
          dismiss()
        }
      },
      message: {
        Text(viewModel.mutationRetryMessage ?? "")
      }
    )
  }

  private var visibleFields: [ReorganizeSettingField] {
    ReorganizeSettingField.allCases.filter { field in
      switch field {
      case .fromHistory:
        viewModel.isFromHistory
      case .episodeGroup:
        isTV && viewModel.mediaSource == .themoviedb
      case .season, .episodeDetail, .episodeFormat, .episodeOffset:
        isTV
      default:
        true
      }
    }
  }

  private var isTV: Bool { viewModel.form.type_name == "电视剧" }

  /// 左栏居中的说明，只说明当前设置项；焦点在按钮上时留空。
  private var helpText: String? {
    if focusedField == .targetPath, let path = viewModel.matchDescription {
      return "当前匹配目录：\(path)"
    }
    return focusedField?.help(isBatch: records.count > 1)
  }

  // MARK: - 左栏

  /// 要整理的记录。单条：文件名、识别结果（片名 · 类型 · 季集）、整理状态和方式、失败原因。
  /// 多条：记录数量、涉及的片名、成功与失败各几条。
  @ViewBuilder
  private var header: some View {
    if records.count > 1 {
      batchHeader
    } else if let record = records.first {
      recordHeader(record)
    }
  }

  private func recordHeader(_ record: TransferHistory) -> some View {
    let fileName =
      manualTransferPreviewFileName(from: record.src ?? record.src_fileitem?.path)
      ?? MediaIdentifier.normalizedString(record.title) ?? "整理记录"
    let mediaLine = [
      MediaIdentifier.normalizedString(record.title),
      MediaIdentifier.normalizedString(record.type),
      record.seasonEpisodeDisplay,
    ].compactMap { $0 }.joined(separator: " · ")

    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        // 只是文件名，用和「添加下载」种子标题一样的字号。
        Text(fileName)
          .font(.callout.bold())
          .lineLimit(8)
          .fixedSize(horizontal: false, vertical: true)
        if !mediaLine.isEmpty {
          Text(mediaLine)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
      }

      SheetInfoTags {
        statusTag(isSuccess: record.status.value, text: record.status.value ? "整理成功" : "整理失败")
        if let mode = MediaIdentifier.normalizedString(record.mode) {
          SheetInfoTag(systemImage: AppSymbol.transferMode, text: transferModeDisplayName(for: mode))
        }
        if let size = record.src_fileitem?.size {
          SheetInfoTag(systemImage: AppSymbol.size, text: size.formattedBytes())
        }
      }
      .padding(.top, 16)

      // 失败原因和上面的标签同样是小字，属于记录信息，不和居中的说明混淆。
      if let reason = record.failureReason() {
        Text(reason)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 8)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var batchHeader: some View {
    var seen = Set<String>()
    let titles = records.compactMap { MediaIdentifier.normalizedString($0.title) }
      .filter { seen.insert($0).inserted }
    let successCount = records.filter(\.status.value).count
    let failureCount = records.count - successCount

    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 8) {
        Text("\(records.count) 条整理记录")
          .font(.callout.bold())
        if !titles.isEmpty {
          Text(titles.joined(separator: "、"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(3)
        }
      }

      SheetInfoTags {
        if successCount > 0 {
          statusTag(isSuccess: true, text: "\(successCount) 条成功")
        }
        if failureCount > 0 {
          statusTag(isSuccess: false, text: "\(failureCount) 条失败")
        }
      }
      .padding(.top, 16)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func statusTag(isSuccess: Bool, text: String) -> some View {
    SheetInfoTag(
      systemImage: isSuccess ? AppSymbol.success : AppSymbol.failure, text: text)
  }

  /// 出错原因：加载失败优先，其次是当前整理方式不受支持，最后是整理或预览的结果。
  /// 加载失败、整理方式不受支持、媒体 ID 格式不对，最后是整理或预览的结果。
  /// 媒体 ID 的问题也放在这里，不在设置列里插一行红字，免得后面的行跟着跳。
  private var statusMessage: String? {
    viewModel.loadErrorMessage
      ?? viewModel.transferTypeGateMessage
      ?? (viewModel.isMediaIdValid ? nil : MediaSearchSource.invalidManualIdMessage)
      ?? viewModel.errorMessage
  }

  private var isTransferActionDisabled: Bool {
    viewModel.loadErrorMessage != nil
      || !viewModel.isMediaIdValid
      || viewModel.transferTypeGateMessage != nil
  }

  /// 只有加载失败时提供「重试」。整理失败时直接再按「开始整理」，不另设按钮重复提交。
  private var retryAction: (() -> Void)? {
    guard viewModel.loadErrorMessage != nil else { return nil }
    return {
      guard !viewModel.isLoading else { return }
      Task { await viewModel.loadConfig() }
    }
  }

  @ViewBuilder
  private var actions: some View {
    SheetRetryingMessage(
      message: statusMessage,
      isBusy: viewModel.isLoading || viewModel.isSubmitting || viewModel.isPreviewing,
      retry: retryAction
    ) {
      isStartFocused = true
    }

    VStack(spacing: 18) {
      SheetActionButton(
        title: "开始整理",
        systemImage: AppSymbol.reorganize,
        loadingTitle: viewModel.isLoading ? "加载中" : "整理中",
        isLoading: viewModel.isSubmitting || viewModel.isLoading,
        // 预览和整理不同时进行。预览是按下面的按钮开始的，焦点在那边，这里禁用不会让焦点跳走。
        isDisabled: isTransferActionDisabled || viewModel.isPreviewing,
        focus: $isStartFocused
      ) {
        viewModel.prepareSubmission()
      }

      SheetActionButton(
        title: "预览整理结果",
        loadingTitle: "预览中",
        isLoading: viewModel.isPreviewing,
        isDisabled: isTransferActionDisabled || viewModel.isLoading || viewModel.isSubmitting
      ) {
        Task {
          if (await viewModel.preview()).shouldPresent {
            showPreview = true
          }
        }
      }
    }
  }

  // MARK: - 设置行

  /// 选项随后端版本变化；目录方式不可用时不再提供「自动」。
  private var transferTypeOptions: [PickerOption<String>] {
    viewModel.selectableTransferTypes.map { value in
      PickerOption(title: ReorganizeTransferCapability.title(for: value), value: value)
    }
  }

  private var directoryOptions: [PickerOption<String?>] {
    var options = viewModel.targetDirectoryOptions.map {
      PickerOption<String?>(title: $0.title, value: $0.value,
        detail: $0.value.isEmpty && viewModel.matchedTarget != nil ? "已匹配" : nil)
    }
    if let match = viewModel.matchDescription {
      options.insert(PickerOption(title: "采用匹配的目录设置", value: nil, detail: match), at: 1)
    }
    if !options.contains(where: { $0.value == viewModel.targetDirectorySelection }) {
      options.append(PickerOption(title: viewModel.form.target_path, value: viewModel.targetDirectorySelection))
    }
    return options
  }

  private func directorySetting(_ title: String, _ binding: Binding<Bool?>, matched: Bool?) -> some View {
    SheetPicker(
      title: title, selection: binding,
      options: [
        PickerOption(title: "跟随目录", value: nil, detail: matched.map { $0 ? "开" : "关" }),
        PickerOption(title: "开", value: true),
        PickerOption(title: "关", value: false),
      ])
  }

  @ViewBuilder
  private func row(_ field: ReorganizeSettingField) -> some View {
    switch field {
    case .mediaType:
      SheetPicker(
        title: field.title,
        selection: Binding(
          get: { viewModel.form.type_name ?? "" },
          set: { viewModel.selectMediaType($0.isEmpty ? nil : $0) }
        ),
        options: [
          PickerOption(title: "自动", value: ""),
          PickerOption(title: "电影", value: "电影"),
          PickerOption(title: "电视剧", value: "电视剧"),
        ]
      )
    case .mediaSource:
      SheetPicker(
        title: field.title,
        selection: Binding(
          get: { viewModel.usesDefaultSource ? nil : viewModel.mediaSource },
          set: { viewModel.selectMediaSource($0) }
        ),
        options: [PickerOption<MediaSearchSource?>(title: "自动", value: nil,
          detail: viewModel.usesDefaultSource ? sources.title(for: viewModel.mediaSource) : nil)]
          + sources.options(including: viewModel.mediaSource).map {
            PickerOption(title: $0.title, value: $0.source)
          }
      )
    case .mediaId:
      ManualMediaIdField(
        source: viewModel.mediaSource, sourceTitle: sources.title(for: viewModel.mediaSource),
        isInline: true, mediaId: $viewModel.mediaId
      ) { mediaId, media in
        viewModel.selectManualMedia(media, mediaId: mediaId)
      }
    case .targetPath:
      let matched = viewModel.matchedTarget
      SheetPicker(
        title: field.title,
        selection: Binding<String?>(
          get: { viewModel.targetDirectorySelection },
          set: { value in
            if let value { viewModel.selectTargetPath(value) }
            else if let matched { viewModel.applyMatchedTarget(matched) }
          }
        ),
        options: directoryOptions,
        // 目录还没加载出来时只能是「自动」，菜单里提示正在加载。
        unavailableMessage: viewModel.isLoading ? "正在加载…" : nil
      )
    case .targetStorage:
      SheetPicker(
        title: field.title,
        selection: Binding(
          get: { viewModel.targetStorageSelection ?? "" },
          set: { viewModel.selectTargetStorage($0.isEmpty ? nil : $0) }
        ),
        options: [PickerOption(title: "自动", value: "")]
          + viewModel.targetStorageOptions,
        unavailableMessage: viewModel.isLoading ? "正在加载…" : nil
      )
    case .transferType:
      SheetPicker(
        title: field.title,
        selection: Binding(
          get: { viewModel.form.transfer_type ?? "" },
          set: { viewModel.selectTransferType($0.isEmpty ? nil : $0) }
        ),
        options: transferTypeOptions
      )
    case .typeFolder:
      directorySetting(field.title, $viewModel.form.library_type_folder, matched: viewModel.matchedTarget?.library_type_folder)
    case .categoryFolder:
      directorySetting(field.title, $viewModel.form.library_category_folder, matched: viewModel.matchedTarget?.library_category_folder)
    case .scrape:
      directorySetting(field.title, $viewModel.form.scrape, matched: viewModel.matchedTarget?.scrape)
    case .fromHistory:
      Toggle(
        field.title,
        isOn: Binding(
          get: { viewModel.form.from_history },
          set: { viewModel.form.from_history = $0 }
        )
      )
    case .episodeGroup:
      SheetPicker(
        title: field.title,
        selection: Binding(
          get: { viewModel.form.episode_group ?? "" },
          set: { viewModel.form.episode_group = $0.isEmpty ? nil : $0 }
        ),
        options: viewModel.episodeGroupOptions,
        // 加载剧集组期间保持可聚焦但忽略点击，避免焦点跳走
        // 没填 ID 时也能移上去看说明，菜单里提示先填 ID；加载剧集组期间提示正在加载。
        unavailableMessage: viewModel.mediaId.trimmingCharacters(in: .whitespacesAndNewlines)
          .isEmpty ? "请先填写 TMDB ID" : viewModel.isEpisodeGroupsLoading ? "正在加载…" : nil
      )
      .task(id: viewModel.episodeGroupQueryKey) {
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled else { return }
        await viewModel.loadEpisodeGroups()
      }
    case .season:
      SheetInlineTextField(
        title: field.title,
        text: Binding(
          get: { viewModel.form.season.map(String.init) ?? "" },
          set: { viewModel.form.season = Int($0) }
        ),
        keyboardType: .numberPad
      )
    case .episodeDetail:
      SheetInlineTextField(
        title: field.title,
        text: optionalText(\.episode_detail)
      )
      .disabled(viewModel.isEpisodeDetailDisabled)
    case .episodeFormat:
      SheetInlineTextField(
        title: field.title,
        text: optionalText(\.episode_format)
      )
    case .episodeOffset:
      SheetInlineTextField(
        title: field.title,
        text: optionalText(\.episode_offset),
        keyboardType: .numbersAndPunctuation
      )
    case .part:
      SheetInlineTextField(
        title: field.title,
        text: optionalText(\.episode_part)
      )
    case .minFileSize:
      SheetInlineTextField(
        title: field.title,
        text: Binding(
          get: { viewModel.form.min_filesize == 0 ? "" : String(viewModel.form.min_filesize) },
          set: { viewModel.form.min_filesize = Int($0) ?? 0 }
        ),
        keyboardType: .numberPad
      )
    }
  }

  /// 可选文字字段：清空即不传。
  private func optionalText(_ keyPath: WritableKeyPath<ReorganizeForm, String?>) -> Binding<String> {
    Binding(
      get: { viewModel.form[keyPath: keyPath] ?? "" },
      set: { viewModel.form[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
    )
  }
}

/// 整理大面板里的一项设置：标题、说明和出现顺序。
///
/// 顺序与 Web 整理对话框一致：目的存储、整理方式、目的目录，媒体类型、来源、ID，
/// 剧集相关项（只在电视剧时出现），Part、最小文件大小，最后是几个开关。
/// 设置最少时也有十二项、第一列六项，所以会让其他项增减的媒体类型、媒体来源
/// 和带搜索的媒体 ID 始终在第一列原位，两列重排时焦点不跳。
/// 刮削和两个分目录开关一直显示（与 Web 一致）；目的目录为自动时不改动就按目录设置。
enum ReorganizeSettingField: Hashable, CaseIterable {
  case targetStorage, transferType, targetPath
  case mediaType, mediaSource, mediaId
  case episodeGroup, season, episodeDetail, episodeFormat, episodeOffset
  case part, minFileSize
  case typeFolder, categoryFolder, scrape, fromHistory

  var title: String {
    switch self {
    case .mediaType: "媒体类型"
    case .mediaSource: "媒体来源"
    case .mediaId: "媒体 ID"
    case .targetPath: "目的目录"
    case .targetStorage: "目的存储"
    case .transferType: "整理方式"
    case .typeFolder: "按类型分目录"
    case .categoryFolder: "按类别分目录"
    case .scrape: "刮削元数据"
    case .fromHistory: "复用历史识别信息"
    case .episodeGroup: "剧集组"
    case .season: "指定季"
    case .episodeDetail: "指定集数"
    case .episodeFormat: "集数定位"
    case .episodeOffset: "集数偏移"
    case .part: "指定 Part"
    case .minFileSize: "最小文件大小"
    }
  }

  /// 当前项的说明，最多两行（左栏宽度下约 34 个字）。
  /// 写给家里所有人看，不提后台设置里的概念；含义已对照 MoviePilot 后端与 Web。
  func help(isBatch: Bool) -> String {
    switch self {
    case .targetStorage: "整理后文件存放的存储；自动表示按默认规则。"
    case .transferType: "文件的整理方式，如复制、移动、硬链接；自动表示按默认规则。"
    case .targetPath: "整理后文件存放的媒体库目录；自动表示按默认规则匹配。"
    case .mediaType: "文件的媒体类型；自动表示按文件名识别。选择电视剧后可指定季与集。"
    case .mediaSource: "媒体 ID 所属的数据源；填写 ID 后，识别与刮削均使用此来源。"
    case .mediaId: "正确的媒体编号，可通过搜索查找；留空则自动识别。"
    case .episodeGroup: "按指定剧集组划分季与集；须先填写 TMDB ID。"
    case .season: "文件所属的季；留空则自动识别。"
    case .episodeDetail: "文件对应的集数，如 3；1,10 表示第 1 至 10 集。留空则自动识别。"
    case .episodeFormat: "用 {ep} 标出文件名中集数的位置，不符合的文件将被跳过。"
    case .episodeOffset: "对识别出的集数进行调整，如 -10 或 EP*2。"
    case .part: "分段文件的标记，如 part1，将加入整理后的文件名。"
    case .minFileSize: "仅整理大于此大小的视频文件，单位 MB；字幕不受限制。"
    case .typeFolder: "在目的目录下按电影、电视剧建立子目录；未调整时按默认规则。"
    case .categoryFolder: "在目的目录下按类别建立子目录，如华语电影；未调整时按默认规则。"
    case .scrape: "整理后生成海报、简介等媒体信息文件；未调整时按默认规则。"
    case .fromHistory:
      isBatch
        ? "使用各条记录已识别的媒体、季与集，替代手动填写的识别信息。"
        : "使用这条记录已识别的媒体、季与集，替代手动填写的识别信息。"
    }
  }

}

/// 翻回第一条时，系统滚到看得见它就停，标题会贴着面板顶边。停下的位置离顶部不远时直接回到最上面，
/// 焦点所在的那条仍在屏内。
private nonisolated struct ReorganizePreviewTop: ScrollTargetBehavior {
  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    if target.rect.minY < 120 { target.rect.origin.y = 0 }
  }
}

struct ReorganizePreviewSheet: View {
  let preview: ManualTransferPreviewData
  @State private var detail: ManualTransferPreviewItem?

  /// 与统一阅读 Sheet 同规格：1500×900，内边距 72/64，标题 `.title3` 加粗。
  /// 标题和统计跟着列表一起滚，上下边距也在滚动内容里，往下翻时整个面板都用来显示列表。
  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        header
          .padding(.bottom, 12)
        ForEach(Array(preview.items.enumerated()), id: \.offset) { _, item in
          Button {
            detail = item
          } label: {
            previewRow(item)
          }
          .buttonStyle(TextCardButtonStyle(emphasizesFocus: true, isFullWidthRow: true))
        }
      }
      .padding(.horizontal, ReadingSheetLayout.horizontalPadding)
      .padding(.vertical, ReadingSheetLayout.verticalPadding)
    }
    .scrollTargetBehavior(ReorganizePreviewTop())
    .focusSection()
    .overlay {
      if preview.items.isEmpty { EmptyDataView(title: "暂无预览结果") }
    }
    .sheetPanelFrame(width: ReadingSheetLayout.sheetWidth, height: ReadingSheetLayout.sheetHeight)
    .sheet(isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
      if let detail {
        ReadingSheet(title: "整理预览详情", blocks: detail.readingBlocks)
      }
    }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("整理预览")
        .font(.title3.bold())
      summary
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
      if let message = preview.message, !message.isEmpty {
        // 再高的话，翻回第一条时标题露不出来，见 `ReorganizePreviewTop`。每个文件的完整原因在详情里，
        // 没有条目时没有详情可看，全部写出来。
        Text(message)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(preview.items.isEmpty ? nil : 3)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  /// 「共 12 个 · 可整理 11 · 将跳过 2 · 失败 1」，没有跳过或失败时不写。
  private var summary: Text {
    let skipped = preview.items.count { $0.overwrite_skipped == true }
    let failed = preview.summary.failed
    var text = Text(verbatim: "共 \(preview.summary.total) 个 · 可整理 \(preview.summary.success)")
    if skipped > 0 {
      text = Text("\(text) · \(Text(verbatim: "将跳过 \(skipped)").foregroundStyle(.orange))")
    }
    if failed > 0 {
      text = Text("\(text) · \(Text(verbatim: "失败 \(failed)").foregroundStyle(.red))")
    }
    return text
  }

  /// 左边是原文件，右边是整理后的文件，都只写文件名和所在目录；完整路径在详情里。
  private func previewRow(_ item: ManualTransferPreviewItem) -> some View {
    let isSkipped = item.overwrite_skipped == true
    return HStack(alignment: .firstTextBaseline, spacing: 20) {
      fileColumn(
        name: manualTransferPreviewFileName(from: item.source) ?? item.title ?? "未知文件",
        directory: manualTransferPreviewDirectory(from: item.source)
      )

      Image(systemName: AppSymbol.arrowRight)
        .foregroundStyle(item.previewTint ?? .secondary)
        .accessibilityLabel(isSkipped ? "将跳过" : item.success ? "整理后" : "无法整理")

      fileColumn(
        name: manualTransferPreviewFileName(from: item.target)
          ?? (item.success ? item.title ?? "未生成目标文件" : "无法生成目标文件"),
        directory: manualTransferPreviewDirectory(from: item.target) ?? item.target_dir,
        tint: item.previewTint,
        message: isSkipped ? "按覆盖规则跳过已有文件" : item.message
      )
    }
    .padding(.horizontal, 24)
    .padding(.vertical, 18)
  }

  private func fileColumn(
    name: String,
    directory: String?,
    tint: Color? = nil,
    message: String? = nil
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(name)
        .foregroundStyle(tint ?? .primary)
        .lineLimit(2)
      if let directory, !directory.isEmpty {
        Text(directory)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      if let message, !message.isEmpty {
        Text(message)
          .font(.caption)
          .foregroundStyle(tint ?? .secondary)
          .lineLimit(2)
      }
    }
    .multilineTextAlignment(.leading)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension ManualTransferPreviewItem {
  var previewTint: Color? {
    if overwrite_skipped == true { return .orange }
    return success ? nil : .red
  }

  var readingBlocks: [ReadingBlock] {
    var blocks: [ReadingBlock] = [.field("源文件", source ?? "未知"), .field("目标文件", target ?? target_dir ?? "未知")]
    if overwrite_skipped == true { blocks.append(ReadingBlock("按覆盖规则跳过已有文件。")) }
    if let message { blocks.append(ReadingBlock(message)) }
    if let failure_stage { blocks.append(.field("失败阶段", failure_stage)) }
    if let recovery_action { blocks.append(.field("处理建议", recovery_action)) }
    if let org_string { blocks.append(.field("原始名称", org_string)) }
    if let apply_words, !apply_words.isEmpty { blocks.append(.field("识别词", apply_words.joined(separator: "、"))) }
    if let resource_team { blocks.append(.field("制作组", resource_team)) }
    if let customization { blocks.append(.field("自定义信息", customization)) }
    return blocks
  }
}
