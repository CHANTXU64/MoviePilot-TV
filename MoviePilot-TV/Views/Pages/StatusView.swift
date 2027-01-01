import SwiftUI

/// 顶部仪表盘卡片的纯派生计算：把存储占比和警戒级别抽成纯逻辑，便于直接验证边界。
enum StatusDashboardMetrics {
  enum StorageSeverity: Equatable, Sendable {
    case normal
    case warning
    case critical
  }

  /// 有效存储占比（0...1）；存储未获取或总容量无效（<= 0）时返回 nil。
  static func storageRatio(for storage: Storage?) -> Double? {
    guard let storage, storage.total_storage > 0 else { return nil }
    return min(1, max(0, storage.percent))
  }

  /// 媒体库的硬盘常年用得较满，阈值定高一些，避免平时就变色。
  static func storageSeverity(for ratio: Double) -> StorageSeverity {
    if ratio >= 0.95 { return .critical }
    if ratio >= 0.90 { return .warning }
    return .normal
  }
}

/// 系统状态视图：展示媒体库统计、服务器存储空间、实时下载器状态、下载任务与媒体整理历史
struct StatusView: View {
  @ObservedObject private var apiService: APIService
  /// 页面顶部锚点：焦点回到下载区标题行时滚回这里，让随内容滚出屏幕的 Tab 栏重新出现。
  private static let topAnchorID = "StatusPageTopAnchor"

  /// 剧集统计投影：后端 nil 表示所有媒体服务均未提供，显示“未获取”；真实 0/正数原样显示。
  static func episodeCountText(_ count: Int?) -> String {
    count.map(String.init) ?? "未获取"
  }

  private let isSelected: Bool
  @StateObject private var viewModel: StatusViewModel
  @StateObject private var transferHistoryViewModel: TransferHistoryViewModel
  @StateObject private var imageLifecycleCoordinator: ImageNavigationCoordinator
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(apiService: APIService, isSelected: Bool = true) {
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: StatusViewModel(apiService: apiService))
    _transferHistoryViewModel = StateObject(wrappedValue: TransferHistoryViewModel(apiService: apiService))
    _imageLifecycleCoordinator = StateObject(wrappedValue: ImageNavigationCoordinator(apiService: apiService))
    self.isSelected = isSelected
  }

  var body: some View {
    ScrollViewReader { scrollProxy in
      ScrollView {
        VStack(spacing: 0) {
          // 顶部锚点不画内容，只给 `scrollTo` 一个稳定落点。
          Color.clear
            .frame(height: 1)
            .id(Self.topAnchorID)

          // 媒体库统计、存储空间与下载器概览仅对 superuser 展示；
          // manage-only 不请求这些 Dashboard 数据，隐藏整组。
          if viewModel.canRequestSuperUserEndpoints {
            VStack(spacing: 14) {
              HStack(spacing: 20) {
                LibraryOverviewCard(
                  statistic: viewModel.statistic,
                  storage: viewModel.storage,
                  unavailableValueText: viewModel.unavailableValueText
                )
                DownloaderOverviewCard(
                  info: viewModel.downloader,
                  unavailableValueText: viewModel.unavailableValueText
                )
              }
              // 左右两张卡片等高。
              .fixedSize(horizontal: false, vertical: true)

              if let reason = viewModel.refreshFailureReason {
                Label(
                  viewModel.statistic == nil ? reason : "概览显示的是之前的数据。" + reason,
                  systemImage: AppSymbol.warning
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
              }
            }
            .padding(.bottom, 20)

            Divider()
          }

          if viewModel.accessPolicy.canManageDownloads {
            DownloadTaskView(apiService: apiService, isSelected: isSelected) {
              // 焦点进入下载区标题行时把页面滚回顶部：
              // Tab 栏随内容一起滚出屏幕，不回到顶部就只能按返回键把它叫回来。
              withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                scrollProxy.scrollTo(Self.topAnchorID, anchor: .top)
              }
            }
            .padding(.vertical, 20)
          }

          if viewModel.accessPolicy.canViewHistory {
            if viewModel.accessPolicy.canManageDownloads { Divider() }
            TransferHistoryView(
              viewModel: transferHistoryViewModel,
              isSelected: isSelected,
              keepsRowsMounted: TransferHistoryView.shouldMountRows(
                isSelected: isSelected,
                isStackForeground: imageLifecycleCoordinator.rootLifecycle.isStackForeground
              )
            )
            .padding(.vertical, 20)
          }
        }
      }
    }
    // 挂在 ScrollView 外：整理历史很长时，加载框也居中在当前可视区域，不会随列表滚出屏幕。
    .overlay {
      if transferHistoryViewModel.isMutatingHistory {
        BlockingProgressOverlay(text: transferHistoryViewModel.mutationProgressText)
      }
    }
    .task(id: isSelected) {
      guard isSelected, viewModel.canRequestSuperUserEndpoints else { return }
      await viewModel.refreshAllData()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { break }
        await SessionOperation.$isBackground.withValue(true) {
          await viewModel.refreshAllData(isPolling: true)
        }
      }
    }
    .environment(\.pageImageLifecycle, imageLifecycleCoordinator.rootLifecycle)
    .onAppear { updateImageLifecycle() }
    .onChange(of: isSelected) { _, _ in updateImageLifecycle() }
    .onChange(of: scenePhase) { _, _ in updateImageLifecycle() }
  }

  private func updateImageLifecycle() {
    imageLifecycleCoordinator.setStackPresentation(
      isSelected: isSelected,
      scenePhase: scenePhase
    )
  }
}

// MARK: - 顶部概览卡片

/// 概览卡片只放两行小字，尽量少占高度，把位置留给下面的下载任务和整理记录。
private struct OverviewCard<FirstLine: View, SecondLine: View>: View {
  @ViewBuilder let firstLine: () -> FirstLine
  @ViewBuilder let secondLine: () -> SecondLine

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 16, content: firstLine)
      HStack(spacing: 16, content: secondLine)
    }
    .font(.caption)
    .monospacedDigit()
    .lineLimit(1)
    .minimumScaleFactor(0.75)
    .padding(.horizontal, 26)
    .padding(.vertical, 24)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    // 卡片不可聚焦，底板与其他文字卡片未聚焦时一致。
    .textCardFocusAppearance(isFocused: false)
  }
}

/// 一项概览数据：灰色名称后面跟数值。
private struct OverviewItem<Title: View>: View {
  let value: String
  let isAvailable: Bool
  /// 数量、速度这类主要数据用大一号的粗体。
  var isProminent = false
  @ViewBuilder let title: () -> Title

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      title()
        .foregroundStyle(.secondary)
      Text(value)
        // 还没拿到数据时字号不变，卡片高度不会跳。
        .font(isProminent ? .callout.weight(isAvailable ? .bold : .medium) : .caption)
        .foregroundStyle(isAvailable ? .primary : .secondary)
    }
    .accessibilityElement(children: .combine)
  }
}

/// 带图标的名称。
private struct OverviewTitle: View {
  let title: String
  let symbol: String

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: symbol)
        .accessibilityHidden(true)
      Text(title)
    }
  }
}

private struct LibraryOverviewCard: View {
  let statistic: Statistic?
  let storage: Storage?
  let unavailableValueText: String

  var body: some View {
    OverviewCard {
      count(
        "电影", AppSymbol.movie, statistic.map { String($0.movie_count) },
        isAvailable: statistic != nil)
      count(
        "电视剧", AppSymbol.tv, statistic.map { String($0.tv_count) },
        isAvailable: statistic != nil)
      count(
        "剧集", AppSymbol.episodes, statistic.map { StatusView.episodeCountText($0.episode_count) },
        isAvailable: statistic?.episode_count != nil)
    } secondLine: {
      StorageOverviewRow(storage: storage, unavailableValueText: unavailableValueText)
    }
  }

  private func count(
    _ title: String, _ symbol: String, _ value: String?, isAvailable: Bool
  ) -> some View {
    OverviewItem(value: value ?? unavailableValueText, isAvailable: isAvailable, isProminent: true) {
      OverviewTitle(title: title, symbol: symbol)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct StorageOverviewRow: View {
  let ratio: Double?
  let capacityText: String

  init(storage: Storage?, unavailableValueText: String) {
    ratio = StatusDashboardMetrics.storageRatio(for: storage)
    if let storage, ratio != nil {
      capacityText = "\(Int64(storage.used_storage).formattedBytes()) / \(Int64(storage.total_storage).formattedBytes())"
    } else {
      capacityText = unavailableValueText
    }
  }

  var voiceOverValue: String {
    guard let ratio else { return capacityText }
    return "\(capacityText)，已用 \(Int((ratio * 100).rounded()))%"
  }

  var body: some View {
    HStack(spacing: 16) {
      Text("存储")
        .foregroundStyle(.secondary)
      if let ratio {
        StatusProgressBar(fraction: ratio, tint: storageTint(for: ratio), height: 8)
      } else {
        Spacer(minLength: 0)
      }
      Text(capacityText)
        .foregroundStyle(ratio != nil ? .primary : .secondary)
        .fixedSize()
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("存储")
    .accessibilityValue(voiceOverValue)
  }

  private func storageTint(for ratio: Double) -> Color {
    switch StatusDashboardMetrics.storageSeverity(for: ratio) {
    case .normal: return .primary
    case .warning: return .orange
    case .critical: return .red
    }
  }
}

private struct DownloaderOverviewCard: View {
  let info: DownloaderInfo?
  let unavailableValueText: String

  var body: some View {
    // 和整理记录的行一样：左边是名称，右边是数值，中间留空。
    OverviewCard {
      OverviewTitle(title: "下载器", symbol: AppSymbol.downloader)
        .foregroundStyle(.secondary)
      Spacer(minLength: 24)
      speed("下载", AppSymbol.downloads, info?.download_speed)
      speed("上传", AppSymbol.uploads, info?.upload_speed)
        .padding(.leading, 16)
    } secondLine: {
      OverviewItem(
        value: info.map { Int64($0.free_space).formattedBytes() } ?? unavailableValueText,
        isAvailable: info != nil
      ) { Text("下载器剩余空间") }
      Spacer(minLength: 24)
      OverviewItem(
        value: info.map {
          "↓ \(Int64($0.download_size).formattedBytes())  ↑ \(Int64($0.upload_size).formattedBytes())"
        } ?? unavailableValueText,
        isAvailable: info != nil
      ) { Text("总量") }
    }
  }

  private func speed(_ title: String, _ symbol: String, _ bytesPerSecond: Int?) -> some View {
    OverviewItem(
      value: bytesPerSecond.map { "\(Int64($0).formattedBytes())/s" } ?? unavailableValueText,
      isAvailable: bytesPerSecond != nil,
      isProminent: true
    ) {
      Image(systemName: symbol)
        .accessibilityLabel(title)
    }
  }
}

// MARK: - 状态页共用小组件

/// 状态色块（下载中、成功、失败等），下载任务与整理历史共用；形状与资源卡片的 `TorrentCardTag` 一致。
struct StatusBadge: View {
  let text: String
  let color: Color
  /// 所在的行是否激活。激活后底板变亮，同色文字看不清，改用白字、只留色块表示状态。
  let isRowFocused: Bool

  var body: some View {
    Text(text)
      .font(.caption)
      .lineLimit(1)
      .foregroundStyle(isRowFocused ? .white : color)
      .padding(.horizontal, 10)
      .padding(.vertical, 3)
      .background(color.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
      .fixedSize()
  }
}

/// 存储空间与下载任务的进度条。旁边都有用量或百分比文字，进度条本身不单独给旁白读。
struct StatusProgressBar: View {
  let fraction: Double
  let tint: Color
  let height: CGFloat

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let clamped = min(1, max(0, fraction))
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.white.opacity(0.15))
        if clamped > 0 {
          Capsule()
            .fill(tint)
            .frame(width: max(height, proxy.size.width * clamped))
        }
      }
      .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: clamped)
    }
    .frame(height: height)
    .accessibilityHidden(true)
  }
}

/// 区块内的无权限、失败或空态提示。
struct StatusNoticeCard: View {
  let message: String
  let symbol: String

  var body: some View {
    Label(message, systemImage: symbol)
      .font(.callout)
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity)
      .padding(28)
      .textCardFocusAppearance(isFocused: false)
  }
}
