import SwiftUI

struct TransferHistoryView: View {
  @EnvironmentObject private var apiService: APIService
  /// 没有概览和下载任务时，一屏最多露出 4 行。
  static let initialMountedRowCount = 4

  @ObservedObject var viewModel: TransferHistoryViewModel
  private let isSelected: Bool
  private let keepsRowsMounted: Bool
  @EnvironmentObject private var notificationManager: NotificationManager
  @State private var deleteIntent: TransferHistoryItemMutationIntent? = nil
  @State private var reorganizeIntent: TransferHistoryItemMutationIntent? = nil
  @State private var historyIdToRestoreFocus: Int? = nil
  @State private var isRefreshingAfterReorganize = false
  @State private var itemForInfoSheet: TransferHistory? = nil
  @State private var batchDeleteIntent: TransferHistoryBatchMutationIntent? = nil
  @State private var batchReorganizeIntent: TransferHistoryBatchMutationIntent? = nil
  @State private var localSearchText: String = ""
  @State private var hasActivatedHistoryRows = false
  @FocusState private var focusedHistoryId: Int?
  @FocusState private var isSearchFieldFocused: Bool

  init(
    viewModel: TransferHistoryViewModel,
    isSelected: Bool = true,
    keepsRowsMounted: Bool? = nil
  ) {
    self.viewModel = viewModel
    self.isSelected = isSelected
    self.keepsRowsMounted = keepsRowsMounted ?? isSelected
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 16) {
        Text("媒体整理历史")
          .font(.callout.bold())
          .foregroundStyle(.secondary)
          .accessibilityAddTraits(.isHeader)
          .padding(.leading, 8)

        Spacer()

        HStack(spacing: 20) {
          // 批量操作状态显示
          if !viewModel.selectedIds.isEmpty {
            Button("取消全选(\(viewModel.selectedIds.count))") {
              viewModel.deselectAll()
            }
          }

          ShelfMenuPicker(
            title: "整理状态",
            selection: Binding(
              get: { viewModel.statusFilter },
              set: { applyFilter(.status($0)) }
            ),
            options: [
              PickerOption(title: "全部状态", value: nil),
              PickerOption(title: "成功", value: true),
              PickerOption(title: "失败", value: false),
            ]
          )
          .disabled(viewModel.isMutatingHistory)

          TextField("搜索片名或路径", text: $localSearchText)
            .frame(width: 400)
            .focused($isSearchFieldFocused)
            .onChange(of: isSearchFieldFocused) { _, isFocused in
              guard isFocused else { return }
              activateHistoryRows()
            }
            .onSubmit { applyFilter(.search) }
        }
      }
      .focusSection()

      // 加载中：正在首次加载
      if !keepsRowsMounted {
        EmptyView()
      } else if viewModel.isFirstLoading {
        FirstLoadIndicator(minHeight: nil).padding()
      } else if viewModel.items.isEmpty, let reason = viewModel.listLoadError {
        EmptyDataView(
          title: "未能加载整理历史", description: reason,
          actionTitle: "重试", action: { Task { await viewModel.refresh() } })
      } else if viewModel.items.isEmpty {
        EmptyDataView(title: "没有数据")
      } else {
        // 使用 LazyVStack 提高性能
        LazyVStack(spacing: 16) {
          ForEach(viewModel.items.prefix(mountedRowCount)) { item in
            let isRowSelected = viewModel.selectedIds.contains(item.id)
            ActionRow(
              actions: actionDescriptors(for: item),
              isSelected: isRowSelected,
              onTap: {
                viewModel.toggleSelection(id: item.id)
              },
              onLongPress: {
                itemForInfoSheet = item
              }
            ) { isFocused in
              HStack(alignment: .center, spacing: 18) {
                // 多选勾选框。是否选中由 `ActionRow` 的 `isSelected` 告诉旁白。
                Image(
                  systemName: isRowSelected ? AppSymbol.selected : AppSymbol.unselected
                )
                .font(.body)
                .foregroundStyle(isRowSelected ? .primary : .secondary)
                .frame(width: 36)
                .accessibilityHidden(true)

                TransferHistoryRowView(
                  item: item, isFocused: isFocused, storageDict: viewModel.storageDict
                )
                .frame(maxWidth: .infinity, alignment: .topLeading)
              }
              .padding(.horizontal, 26)
              .padding(.vertical, 20)
              .contentShape(Rectangle())
            }
            .focused($focusedHistoryId, equals: item.id)
          }
          if viewModel.isLoadingMore {
            ListLoadingFooter()
          }
        }
        .padding(.top, 24)
        .padding(.bottom, 30)
        .onChange(of: focusedHistoryId) { _, newId in
          guard isSelected, let newId else { return }
          activateHistoryRows()
          Task {
            await viewModel.loadMore(currentItemId: newId)
          }
        }
      }
    }
    .onAppear { localSearchText = viewModel.searchText }
    .task(id: isSelected) {
      await Self.runAutoRefresh(
        isSelected: isSelected,
        cancelRefresh: { viewModel.cancelRefresh() },
        canRefresh: { !viewModel.isMutatingHistory },
        refresh: { await viewModel.refresh() },
        fetchLatest: { await viewModel.fetchLatest() }
      )
    }
    .onChange(of: isSelected) { _, isSelected in
      guard !isSelected else { return }
      focusedHistoryId = nil
      isSearchFieldFocused = false
    }
    .onChange(of: keepsRowsMounted) { _, keepsRowsMounted in
      guard !keepsRowsMounted else { return }
      hasActivatedHistoryRows = false
    }
    .onChange(of: viewModel.errorMessage) { _, newValue in
      if let message = newValue {
        notificationManager.show(message: message, type: .error)
        viewModel.errorMessage = nil
      }
    }
    .onReceive(apiService.navigationResets) { _ in
      itemForInfoSheet = nil
      viewModel.mutationRetryMessage = nil
      deleteIntent = nil
      reorganizeIntent = nil
      batchDeleteIntent = nil
      batchReorganizeIntent = nil
    }
    .sheet(item: $itemForInfoSheet) { item in
      TransferHistoryDetailSheet(item: item, storageDict: viewModel.storageDict,
        showsRules: apiService.backendVersion.supportsReading("v3.3.7"))
    }
    .sheet(
      item: $reorganizeIntent,
      onDismiss: restoreHistoryFocus
    ) { intent in
      ReorganizeSheet(
        apiService: apiService,
        records: [intent.item],
        fileItem: intent.item.src_fileitem,
        targetStorage: intent.item.dest_storage,
        sourceSession: intent.sourceSession,
        validateBeforeSubmit: {
          try await viewModel.validateBeforeReorganize(
            items: [intent.item],
            sourceSession: intent.sourceSession
          )
        }
      ) {
        isRefreshingAfterReorganize = true
        Task {
          await viewModel.refresh()
          isRefreshingAfterReorganize = false
        }
      }
    }
    // 批量重做弹窗
    .sheet(
      item: $batchReorganizeIntent
    ) { intent in
      ReorganizeSheet(
        apiService: apiService,
        records: intent.items,
        fileItem: nil,
        sourceSession: intent.sourceSession,
        validateBeforeSubmit: {
          try await viewModel.validateBeforeReorganize(
            items: intent.items,
            sourceSession: intent.sourceSession
          )
        }
      ) {
        Task {
          viewModel.deselect(ids: intent.items.map(\.id))
          await viewModel.refresh()
        }
      }
    }
    .alert(
      "操作未执行",
      isPresented: Binding(
        get: { viewModel.mutationRetryMessage != nil },
        set: { if !$0 { viewModel.mutationRetryMessage = nil } }
      ),
      actions: {
        Button("好") { viewModel.mutationRetryMessage = nil }
      },
      message: {
        Text(viewModel.mutationRetryMessage ?? "")
      }
    )
    .alert(
      "确认删除",
      isPresented: Binding(
        get: { deleteIntent != nil },
        set: { if !$0 { deleteIntent = nil } }
      ),
      actions: {
        Button("仅删除记录", role: .destructive) {
          startDelete(deleteSource: false, deleteDest: false)
        }
        Button("删除记录和源文件", role: .destructive) {
          startDelete(deleteSource: true, deleteDest: false)
        }
        Button("删除记录和目标文件", role: .destructive) {
          startDelete(deleteSource: false, deleteDest: true)
        }
        Button("删除记录、源文件和目标文件", role: .destructive) {
          startDelete(deleteSource: true, deleteDest: true)
        }
        Button("取消", role: .cancel) {
          deleteIntent = nil
        }
      },
      message: {
        if let title = deleteIntent?.item.title, !title.isEmpty {
          Text("确认删除《\(title)》的记录吗？此操作不可撤销。")
        } else {
          Text("确认删除该记录吗？此操作不可撤销。")
        }
      }
    )
    // 批量删除确认
    .alert(
      "批量删除确认",
      isPresented: Binding(
        get: { batchDeleteIntent != nil },
        set: { if !$0 { batchDeleteIntent = nil } }
      ),
      actions: {
        Button("仅删除记录", role: .destructive) {
          startBatchDelete(deleteSource: false, deleteDest: false)
        }
        Button("删除记录和源文件", role: .destructive) {
          startBatchDelete(deleteSource: true, deleteDest: false)
        }
        Button("删除记录和目标文件", role: .destructive) {
          startBatchDelete(deleteSource: false, deleteDest: true)
        }
        Button("删除记录、源文件和目标文件", role: .destructive) {
          startBatchDelete(deleteSource: true, deleteDest: true)
        }
        Button("取消", role: .cancel) {
          batchDeleteIntent = nil
        }
      },
      message: {
        Text("确定要删除选中的 \(batchDeleteIntent?.items.count ?? 0) 条记录吗？此操作不可撤销。")
      })
  }

  private func startDelete(deleteSource: Bool, deleteDest: Bool) {
    guard let intent = deleteIntent else { return }
    deleteIntent = nil
    Task {
      await viewModel.deleteHistory(
        item: intent.item,
        deleteSource: deleteSource,
        deleteDest: deleteDest,
        sourceSession: intent.sourceSession
      )
    }
  }

  private func startBatchDelete(deleteSource: Bool, deleteDest: Bool) {
    guard let intent = batchDeleteIntent else { return }
    batchDeleteIntent = nil
    viewModel.deleteSelected(
      items: intent.items,
      deleteSource: deleteSource,
      deleteDest: deleteDest,
      sourceSession: intent.sourceSession
    )
  }

  static let autoRefreshIntervalNanoseconds: UInt64 = 10 * 1_000_000_000
  static let mutationRefreshRetryNanoseconds: UInt64 = 100_000_000

  static func mountedRowCount(totalCount: Int, hasActivatedHistoryRows: Bool) -> Int {
    let validTotalCount = max(0, totalCount)
    return hasActivatedHistoryRows
      ? validTotalCount
      : min(initialMountedRowCount, validTotalCount)
  }

  static func shouldMountRows(isSelected: Bool, isStackForeground: Bool) -> Bool {
    isSelected || isStackForeground
  }

  static func runAutoRefresh(
    isSelected: Bool,
    cancelRefresh: () -> Void = {},
    canRefresh: () -> Bool = { true },
    refresh: () async -> Bool,
    fetchLatest: () async -> Void,
    sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
    isCancelled: () -> Bool = { Task.isCancelled }
  ) async {
    guard isSelected else {
      cancelRefresh()
      return
    }
    while !isCancelled() {
      while !isCancelled(), !canRefresh() {
        await sleep(mutationRefreshRetryNanoseconds)
      }
      guard !isCancelled() else { return }
      if await refresh() {
        break
      }
    }
    guard !isCancelled() else { return }
    while !isCancelled() {
      await sleep(autoRefreshIntervalNanoseconds)
      guard !isCancelled() else { break }
      await SessionOperation.$isBackground.withValue(true) {
        await fetchLatest()
      }
    }
  }

  private func applyFilter(_ change: TransferHistoryViewModel.FilterChange) {
    guard !viewModel.isMutatingHistory else { return }
    viewModel.search(with: localSearchText, change: change)
    localSearchText = viewModel.searchText
  }

  private func restoreHistoryFocus() {
    guard !isRefreshingAfterReorganize else { return }
    guard let id = historyIdToRestoreFocus else { return }

    focusedHistoryId = id
    DispatchQueue.main.async {
      focusedHistoryId = id
      historyIdToRestoreFocus = nil
    }
  }

  private var mountedRowCount: Int {
    Self.mountedRowCount(
      totalCount: viewModel.items.count,
      hasActivatedHistoryRows: hasActivatedHistoryRows
    )
  }

  private func activateHistoryRows() {
    guard isSelected else { return }
    hasActivatedHistoryRows = true
  }

  private func actionDescriptors(for item: TransferHistory) -> [ActionDescriptor] {
    var actions: [ActionDescriptor] = []
    // 卡片创建动作时就绑定来源会话，不能等异步 Task 真正启动后再取当前账号。
    let sourceSession = viewModel.captureMutationSession()
    // 多选后按钮作用于所有选中的记录：标题不变，「批量」和数量放第二行，按钮不变宽。
    let batchSubtitle = viewModel.selectedIds.isEmpty ? nil : "批量 \(viewModel.selectedIds.count)"

    if viewModel.isAiRedoEnabled {
      let isSingleItemPending = viewModel.aiRedoingIds.contains(item.id)
      let title = viewModel.selectedIds.isEmpty && isSingleItemPending ? "AI 整理中" : "AI 自动整理"

      actions.append(
        ActionDescriptor(
          id: "ai-redo",
          title: title,
          subtitle: batchSubtitle,
          icon: AppSymbol.aiReorganize,
          isEnabled: !viewModel.isMutatingHistory,
          action: {
            if viewModel.selectedIds.isEmpty {
              Task {
                await viewModel.triggerAiRedo(
                  for: item,
                  sourceSession: sourceSession
                )
              }
            } else {
              let items = viewModel.selectedItemsSnapshot()
              Task {
                await viewModel.triggerBatchAiRedo(
                  for: items,
                  sourceSession: sourceSession
                )
              }
            }
          }
        )
      )
    }

    actions.append(
      ActionDescriptor(
        id: "redo",
        title: "重新整理",
        subtitle: batchSubtitle,
        icon: AppSymbol.retry,
        isEnabled: !viewModel.isMutatingHistory,
        action: {
          if viewModel.selectedIds.isEmpty {
            historyIdToRestoreFocus = item.id
            reorganizeIntent = TransferHistoryItemMutationIntent(
              item: item,
              sourceSession: sourceSession
            )
          } else {
            let items = viewModel.selectedItemsSnapshot()
            guard !items.isEmpty else { return }
            batchReorganizeIntent = TransferHistoryBatchMutationIntent(
              items: items,
              sourceSession: sourceSession
            )
          }
        }
      )
    )

    actions.append(
      ActionDescriptor(
        id: "delete",
        title: "删除",
        subtitle: batchSubtitle,
        icon: AppSymbol.delete,
        isEnabled: !viewModel.isMutatingHistory,
        role: .destructive,
        action: {
          if viewModel.selectedIds.isEmpty {
            deleteIntent = TransferHistoryItemMutationIntent(
              item: item,
              sourceSession: sourceSession
            )
          } else {
            // 弹窗文案与删除动作共享同一份完整记录快照，不再依赖后续实时列表。
            let items = viewModel.selectedItemsSnapshot()
            guard !items.isEmpty else { return }
            batchDeleteIntent = TransferHistoryBatchMutationIntent(
              items: items,
              sourceSession: sourceSession
            )
          }
        }
      )
    )

    return actions
  }
}

private struct TransferHistoryItemMutationIntent: Identifiable {
  let item: TransferHistory
  let sourceSession: APIServiceSessionSnapshot

  var id: Int { item.id }
}

private struct TransferHistoryBatchMutationIntent: Identifiable {
  let id = UUID()
  let items: [TransferHistory]
  let sourceSession: APIServiceSessionSnapshot
}

func transferModeDisplayName(for mode: String) -> String {
  switch mode {
  case "copy": return "拷贝"
  case "move": return "移动"
  case "link": return "硬链接"
  case "softlink": return "软链接"
  case "reflink": return "引用链接"
  case "rclone_copy": return "Rclone 拷贝"
  case "rclone_move": return "Rclone 移动"
  default: return mode.capitalized
  }
}

private struct TransferHistoryRowView: View {
  let item: TransferHistory
  let isFocused: Bool
  let storageDict: [String: String]

  private struct MetadataPart {
    let text: String
    let isFixedSize: Bool
  }

  private var metadataSummary: [MetadataPart] {
    var parts: [MetadataPart] = []
    if let category = trimmedNonEmpty([item.category]) {
      // 分类名称由用户自定义，可能较长，允许优先截断而不挤掉失败原因或文件大小。
      parts.append(MetadataPart(text: category, isFixedSize: false))
    }
    if let mode = trimmedNonEmpty([item.mode]) {
      parts.append(MetadataPart(text: transferModeDisplayName(for: mode), isFixedSize: true))
    }
    if let size = item.src_fileitem?.size {
      parts.append(MetadataPart(text: size.formattedBytes(), isFixedSize: true))
    }
    return parts
  }

  private func storageDisplayName(for key: String?) -> String? {
    guard let key = trimmedNonEmpty([key]) else { return nil }
    return storageDict[key] ?? key
  }

  /// 行激活后底板变亮，次要文字跟着调亮，保持看得清。
  private var secondary: Color { isFocused ? .primary.opacity(0.8) : .secondary }

  var body: some View {
    let failureReason = item.failureReason(maxLength: 20)

    VStack(alignment: .leading, spacing: 10) {
      // 1. 标题、季集标签与右侧时间
      HStack(spacing: 16) {
        Text(item.title ?? "未知标题")
          .font(.headline)
          .foregroundStyle(isFocused ? Color.primary : Color.primary.opacity(0.9))
          .lineLimit(1)

        if let seasonEpisode = item.seasonEpisodeDisplay {
          TorrentCardTag(text: seasonEpisode)
            .font(.caption)
            .foregroundStyle(secondary)
            .fixedSize()
        }

        Spacer(minLength: 16)

        if let date = trimmedNonEmpty([item.date]) {
          Text(date)
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(secondary)
            .fixedSize()
        }
      }

      // 2. 对齐的源路径与目标路径（中间截断，保留文件名）
      VStack(alignment: .leading, spacing: 6) {
        TransferPathLine(
          role: "源",
          storage: storageDisplayName(for: item.src_storage),
          path: item.src ?? "N/A"
        )
        TransferPathLine(
          role: "目标",
          storage: storageDisplayName(for: item.dest_storage),
          path: item.dest ?? "N/A"
        )
      }
      .foregroundStyle(secondary)

      // 3. 状态、失败原因与次要元数据
      HStack(spacing: 12) {
        StatusBadge(
          text: item.status.value ? "成功" : "失败",
          color: item.status.value ? .green : .red,
          isRowFocused: isFocused
        )

        // 失败记录直接带后端失败原因，截取 20 字符；成功/空白原因不显示，列表保持紧凑。
        if let failureReason {
          Text(failureReason)
            .foregroundStyle(isFocused ? Color.primary : Color.red)
        }

        ForEach(Array(metadataSummary.enumerated()), id: \.offset) { index, part in
          if index > 0 || failureReason != nil {
            Text("·")
              .accessibilityHidden(true)
          }
          Text(part.text)
            .fixedSize(horizontal: part.isFixedSize, vertical: false)
        }
      }
      .font(.caption)
      .monospacedDigit()
      .lineLimit(1)
      .foregroundStyle(secondary)
    }
  }
}

/// 整理记录的源/目标路径行：角色文字留出相同宽度，让两行路径左对齐；路径中间截断，保留文件名。
private struct TransferPathLine: View {
  let role: String
  let storage: String?
  let path: String

  var body: some View {
    HStack(spacing: 12) {
      Text(role)
        .frame(minWidth: 52, alignment: .leading)
        .fixedSize()

      if let storage {
        Text(storage)
          .fixedSize()
      }

      Text(path)
        .truncationMode(.middle)
    }
    .font(.caption2)
    .lineLimit(1)
  }
}

/// 转移历史详情：统一阅读 Sheet 的单栏形式。
struct TransferHistoryDetailSheet: View {
  let item: TransferHistory
  let storageDict: [String: String]
  var showsRules = false

  var body: some View {
    ReadingSheet(title: Self.title(for: item), blocks: Self.blocks(for: item, storageDict: storageDict, showsRules: showsRules))
  }

  /// 片名；电视剧在后面附上季集。
  static func title(for item: TransferHistory) -> String {
    let name = item.title ?? "详情"
    guard let seasonEpisode = item.seasonEpisodeDisplay else { return name }
    return "\(name) \(seasonEpisode)"
  }

  /// 正文：「标签 + 值」两列。源文件、目标文件、失败原因（仅失败记录）一组，
  /// 分隔线后是状态、分类、转移方式、日期、大小。
  static func blocks(for item: TransferHistory, storageDict: [String: String], showsRules: Bool = false) -> [ReadingBlock] {
    let srcStorageName = item.src_storage.flatMap { storageDict[$0] ?? $0 } ?? "未知"
    let destStorageName = item.dest_storage.flatMap { storageDict[$0] ?? $0 } ?? "未知"
    var blocks: [ReadingBlock] = [
      .field("源文件", "[\(srcStorageName)] \(item.src ?? "N/A")"),
      .field("目标文件", "[\(destStorageName)] \(item.dest ?? "N/A")"),
    ]
    if showsRules { blocks += item.episodeRuleBlocks }
    if let reason = item.failureReason() {
      blocks.append(.field("失败原因", reason))
    }
    blocks.append(.divider)
    blocks += [
      .field("状态", item.status.value ? "成功" : "失败"),
      .field("分类", item.category ?? "未知"),
      .field("转移方式", transferModeDisplayName(for: item.mode ?? "未知")),
      .field("日期", item.date ?? "N/A"),
    ]
    if let size = item.src_fileitem?.size {
      blocks.append(.field("大小", size.formattedBytes()))
    }
    return blocks
  }
}

extension TransferHistory {
  var episodeRuleBlocks: [ReadingBlock] {
    [("集数定位", episode_format), ("指定集数", episode_detail), ("集数偏移", episode_offset), ("指定 Part", episode_part)]
      .compactMap { label, value in
        guard let value, !value.isEmpty else { return nil }
        return .field(label, value)
      }
  }
}
