import SwiftUI

/// 下载任务行的纯展示计算：进度条比例与百分比文案，抽成纯逻辑便于边界校验。
nonisolated enum DownloadTaskRowMetrics {
  /// 底部进度条的比例（0...1）；无进度或 <= 0 时返回 nil（不画进度条）。
  static func progressFraction(_ progress: Double?) -> Double? {
    guard let progress, progress > 0 else { return nil }
    return min(1, progress / 100.0)
  }

  /// 右上角进度百分比文案；未提供进度时返回 nil，避免未知显示成 0%。
  /// 与 Web 一样向下取整，没下完不会显示成 100%。
  static func progressText(_ progress: Double?) -> String? {
    guard let progress else { return nil }
    return "\(Int(min(100, max(0, progress)).rounded(.down)))%"
  }
}

struct DownloadTaskView: View {
  private let isSelected: Bool
  /// 焦点回到本区标题行时通知外层把页面滚回顶部（顶部锚点在 `StatusView`）。
  private let onRevealTop: () -> Void
  @StateObject private var viewModel: DownloadTaskViewModel
  @ObservedObject private var apiService: APIService
  @EnvironmentObject private var notificationManager: NotificationManager
  @State private var isExpanded = true
  @State private var settingsTarget: DownloadTaskTarget?
  @FocusState private var focusedHeaderControl: HeaderFocus?

  /// 标题行里可聚焦的两个控件：从下面上来到哪一个都把页面滚回顶部。
  /// 多下载器时先落到选择器，再往右才是「收起/展开」，只绑一个会漏掉选择器那一步。
  private enum HeaderFocus: Hashable {
    case clientPicker
    case expandToggle
  }

  init(apiService: APIService, isSelected: Bool = true, onRevealTop: @escaping () -> Void = {}) {
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: DownloadTaskViewModel(apiService: apiService))
    self.isSelected = isSelected
    self.onRevealTop = onRevealTop
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      HStack(spacing: 16) {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Text("下载任务")
            .bold()
            .accessibilityAddTraits(.isHeader)

          if !viewModel.downloadsPermissionDenied && viewModel.canOperateDownloads {
            Text(viewModel.downloads.count, format: .number.grouping(.never))
              .monospacedDigit()
              .accessibilityLabel("\(viewModel.downloads.count) 个任务")
          }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.leading, 8)

        Spacer()

        HStack(spacing: 20) {
          if !viewModel.downloadsPermissionDenied && viewModel.clients.count > 1 {
            ShelfMenuPicker(
              title: "下载器",
              selection: $viewModel.selectedClient,
              options: viewModel.clients.map { PickerOption(title: $0.name, value: $0.name) }
            ) { "下载器：\($0)" }
            .focused($focusedHeaderControl, equals: .clientPicker)
            .onChange(of: viewModel.selectedClient) { _, _ in
              Task { await viewModel.loadDownloads() }
            }
          }
          Button(isExpanded ? "收起" : "展开") {
            withAnimation {
              isExpanded.toggle()
            }
          }
          .focused($focusedHeaderControl, equals: .expandToggle)
        }
      }
      .focusSection()

      if isExpanded {
        if viewModel.canOperateDownloads, let notice = viewModel.downloadScopeNotice {
          Text(notice)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
        }
        if viewModel.downloadsPermissionDenied {
          StatusNoticeCard(
            message: "当前账号无下载管理权限，请联系管理员在 MoviePilot 后台开启。",
            symbol: AppSymbol.warning
          )
        } else if viewModel.downloads.isEmpty, let reason = viewModel.clientsLoadError {
          StatusNoticeCard(message: reason, symbol: AppSymbol.warning)
        } else if viewModel.pendingLoadState == .loading {
          // 当前下载器还没拿到结果：不显示上一个下载器的任务。
          FirstLoadIndicator(minHeight: nil)
            .padding()
        } else if viewModel.pendingLoadState == .failed, let reason = viewModel.downloadsLoadError {
          StatusNoticeCard(message: reason, symbol: AppSymbol.warning)
        } else if !viewModel.downloads.isEmpty {
          LazyVStack(spacing: 16) {
            ForEach(viewModel.downloads) { item in
              DownloadTaskRow(
                item: item,
                clientName: viewModel.loadedClient,
                viewModel: viewModel,
                edit: { settingsTarget = $0 }
              )
              .disabled(!viewModel.canOperateDownloads)
            }
          }
        } else if !viewModel.canOperateDownloads {
          // 有下载器时标题旁的 0 已经说明没有任务；没有下载器时标题旁没有数字，才需要这句话。
          StatusNoticeCard(message: "暂无下载任务", symbol: AppSymbol.empty)
        }
      }
    }
    .sheet(item: $settingsTarget, onDismiss: {
      Task { await viewModel.loadDownloads() }
    }) { target in
      DownloadTaskSettingsSheet(target: target, api: apiService)
    }
    .onReceive(apiService.navigationResets) { _ in settingsTarget = nil }
    .task(id: isSelected) {
      viewModel.setPresentationActive(isSelected)
      guard isSelected else { return }
      await DownloadTaskView.runAutoRefresh(
        initialLoad: { await viewModel.initialLoad() },
        loadDownloads: { await viewModel.loadDownloads() }
      )
    }
    .onChange(of: isSelected) { _, newValue in
      viewModel.setPresentationActive(newValue)
      // 和 `TransferHistoryView` 一致：切走时清掉本页焦点，不让非活动页的旧焦点状态参与门禁。
      if !newValue { focusedHeaderControl = nil }
    }
    .onChange(of: viewModel.errorMessage) { _, message in
      guard let message else { return }
      notificationManager.show(message: message, type: .error)
      viewModel.errorMessage = nil
    }
    // 焦点进入标题行（选择器或收起/展开）时回顶：此时页面通常停在下面列表的某一行上，
    // 上方全是不可聚焦的统计卡片，焦点引擎只把焦点滚到刚好露出，不会因此回到页面顶部。
    // 标题行内左右移动不重复触发；往下离开标题行时不回顶。
    .onChange(of: focusedHeaderControl) { oldControl, control in
      guard
        Self.shouldRevealTop(
          isSelected: isSelected,
          hadFocus: oldControl != nil,
          hasFocus: control != nil
        )
      else { return }
      onRevealTop()
    }
  }

  /// 标题行回顶的触发门禁：页面在前台，焦点从别处进入标题行。
  /// 标题行内左右移动（`hadFocus` 已为 true）不重复回顶；离开标题行（`hasFocus` 为 false）也不回顶。
  static func shouldRevealTop(isSelected: Bool, hadFocus: Bool, hasFocus: Bool) -> Bool {
    isSelected && hasFocus && !hadFocus
  }

  static let autoRefreshIntervalNanoseconds: UInt64 = 3 * 1_000_000_000

  static func runAutoRefresh(
    initialLoad: () async -> Void,
    loadDownloads: () async -> Void,
    sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
    isCancelled: () -> Bool = { Task.isCancelled }
  ) async {
    await initialLoad()
    while !isCancelled() {
      await sleep(autoRefreshIntervalNanoseconds)
      guard !isCancelled() else { break }
      await SessionOperation.$isBackground.withValue(true) {
        await loadDownloads()
      }
    }
  }
}

/// 显示一个下载任务（种子）的行视图，包含信息、进度和可交互的操作按钮。
private struct DownloadTaskRow: View {
  @EnvironmentObject private var apiService: APIService
  @ObservedObject var item: DownloadingInfo
  let clientName: String
  let viewModel: DownloadTaskViewModel
  let edit: (DownloadTaskTarget) -> Void

  @State private var showingDeleteConfirm = false

  // 核心逻辑修正：完全对齐 Vue 的 `isDownloading` 布尔逻辑
  // 仅当 state 为 "downloading" 时为 true，用于控制“暂停/继续”按钮的状态。
  @State private var isDownloading: Bool
  @State private var isToggling = false

  init(item: DownloadingInfo, clientName: String, viewModel: DownloadTaskViewModel,
    edit: @escaping (DownloadTaskTarget) -> Void) {
    self.edit = edit
    self.item = item
    self.clientName = clientName
    self.viewModel = viewModel
    _isDownloading = State(initialValue: item.state?.lowercased() == "downloading")
  }

  /// 核心交互：对齐 Vue 的 `toggleDownload`
  /// 切换下载状态（暂停/继续）。
  private func toggleDownload() {
    guard !isToggling else { return }
    guard let hash = item.hash else { return }

    isToggling = true
    let shouldStop = isDownloading
    let targetState = !shouldStop
    // 等待服务器真实响应后再翻转，类似 Vue
    Task {
      let operationSuccess: Bool
      if shouldStop {  // 停止
        operationSuccess = await viewModel.stopDownload(clientName: clientName, hash: hash)
      } else {  // 开始
        operationSuccess = await viewModel.startDownload(clientName: clientName, hash: hash)
      }

      // API 调用成功，则写入发起时冻结的目标状态，避免轮询更新后 toggle 反向。
      if operationSuccess {
        isDownloading = targetState
      }
      isToggling = false
    }
  }

  /// 根据当前状态生成的操作按钮描述。
  private var actionDescriptors: [ActionDescriptor] {
    let toggleActionTitle = isDownloading ? "暂停" : "继续"
    let toggleActionIcon = isDownloading ? AppSymbol.pause : AppSymbol.resume

    var actions = [
      ActionDescriptor(
        id: "toggle",
        title: toggleActionTitle,
        icon: toggleActionIcon,
        isEnabled: !isToggling,
        role: .normal,
        action: toggleDownload
      ),
      ActionDescriptor(
        id: "delete",
        title: "删除",
        icon: AppSymbol.delete,
        role: .destructive,
        action: { showingDeleteConfirm = true }
      ),
    ]
    if let target = viewModel.settingsTarget(for: item, clientName: clientName) {
      actions.insert(ActionDescriptor(id: "settings", title: "任务设置", icon: AppSymbol.tabSettings,
        isEnabled: !isToggling, action: { edit(target) }), at: 1)
    }
    return actions
  }

  var body: some View {
    let state = DownloadState(stateString: item.state)
    let title = item.media?.title ?? item.name ?? "未知任务"
    let torrentTitle = trimmedNonEmpty([item.title]).flatMap { $0 == title ? nil : $0 }
    let progressText = DownloadTaskRowMetrics.progressText(item.progress)

    ActionRow(
      actions: actionDescriptors
    ) { isFocused in
      // MARK: - 主内容
      // 行激活后底板变亮，次要文字跟着调亮，保持看得清。
      let secondary = isFocused ? Color.primary.opacity(0.8) : Color.secondary

      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 16) {
          Text(title)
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

          if let progressText {
            Text(progressText)
              .font(.callout.bold())
              .monospacedDigit()
              .fixedSize()
          }
        }

        if let torrentTitle {
          Text(torrentTitle)
            .font(.caption)
            .foregroundStyle(secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }

        HStack(spacing: 20) {
          StatusBadge(text: state.displayText, color: state.color, isRowFocused: isFocused)
          statsBar
            .foregroundStyle(secondary)
        }
      }
      .padding(.horizontal, Self.horizontalPadding)
      .padding(.top, 20)
      .padding(.bottom, 32)
      .frame(maxWidth: .infinity, alignment: .topLeading)
    } progressBar: {
      // 离底边留出距离，不会被「聚焦增强显示」的白边盖住。
      if let fraction = DownloadTaskRowMetrics.progressFraction(item.progress) {
        StatusProgressBar(fraction: fraction, tint: state.color, height: 5)
          .padding(.horizontal, Self.horizontalPadding)
          .padding(.bottom, 14)
      }
    }
    .onReceive(apiService.navigationResets) { _ in showingDeleteConfirm = false }
    .alert("将永久删除任务及已下载文件，确认继续？", isPresented: $showingDeleteConfirm) {
      Button("删除", role: .destructive) {
        if let hash = item.hash {
          Task { await viewModel.deleteDownload(clientName: clientName, hash: hash) }
        }
      }
      Button("取消", role: .cancel) {}
    }
    .onChange(of: item.state) { _, newState in
      // 实时同步来自服务器的状态变更
      isDownloading = newState?.lowercased() == "downloading"
    }
  }

  private static let horizontalPadding: CGFloat = 26

  private var statsBar: some View {
    let timeLeft = trimmedNonEmpty([item.left_time]).flatMap { $0.contains("∞") ? nil : $0 }
    let downloadSpeed = "\(item.dlspeed ?? "0B")/s"
    let uploadSpeed = "\(item.upspeed ?? "0B")/s"

    return HStack(spacing: 20) {
      if let size = item.size {
        Text(size.formattedBytes())
      }
      Text("↓ \(downloadSpeed)")
        .accessibilityLabel("下载 \(downloadSpeed)")
      Text("↑ \(uploadSpeed)")
        .accessibilityLabel("上传 \(uploadSpeed)")
      if let timeLeft {
        Text("剩余 \(timeLeft)")
      }
    }
    .font(.caption)
    .monospacedDigit()
    .lineLimit(1)
  }
}

// MARK: - 下载状态语义 (DownloadState)

/// 表示下载状态的枚举，提供类型安全的替代方案来替代基于字符串的检查。
private enum DownloadState {
  case downloading
  case paused
  case stalled
  case uploading
  case checking
  case error
  case missing
  case queued
  case unknown(String)

  init(stateString: String?) {
    guard let state = stateString?.lowercased() else {
      self = .unknown("未知")
      return
    }

    if state.contains("downloading") {
      self = .downloading
    } else if state.contains("paused") {
      self = .paused
    } else if state.contains("stalled") {
      self = .stalled
    } else if state.contains("uploading") {
      self = .uploading
    } else if state.contains("checking") {
      self = .checking
    } else if state.contains("error") {
      self = .error
    } else if state.contains("missing") {
      self = .missing
    } else if state.contains("queued") {
      self = .queued
    } else {
      self = .unknown(state.capitalized)
    }
  }

  /// 用于UI上显示的本地化状态文本。
  var displayText: String {
    switch self {
    case .downloading: "下载中"
    case .paused: "已暂停"
    case .stalled: "排队中"
    case .uploading: "做种中"
    case .checking: "校验中"
    case .error: "错误"
    case .missing: "文件丢失"
    case .queued: "等待中"
    case .unknown(let str): str
    }
  }

  /// 与每个状态关联的颜色。
  var color: Color {
    switch self {
    case .downloading: .green
    case .paused: .yellow
    case .stalled: .orange
    case .uploading: .blue
    case .error, .missing: .red
    case .checking, .queued, .unknown: .secondary
    }
  }
}
