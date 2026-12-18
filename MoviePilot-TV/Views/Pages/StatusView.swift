import SwiftUI

/// 系统状态视图：展示媒体库统计、服务器存储空间以及实时下载器状态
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
            MediaStatCard(
              statistic: viewModel.statistic,
              unavailableValueText: viewModel.unavailableValueText
            )
            .padding(.bottom, 20)

            HStack(alignment: .top, spacing: 20) {
              StorageView(
                storage: viewModel.storage,
                downloader: viewModel.downloader,
                unavailableValueText: viewModel.unavailableValueText
              )
              DownloaderCard(
                info: viewModel.downloader,
                unavailableValueText: viewModel.unavailableValueText
              )
            }
            .padding(.bottom, 20)

            if let reason = viewModel.refreshFailureReason {
              Text(viewModel.statistic == nil ? reason : "概览显示的是之前的数据。" + reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)
            }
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
          await viewModel.refreshAllData()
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

private struct MiniStat: View {
  let title: String
  let value: String
  let icon: String

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: icon)
      Text(title)
      Text(value)
        .foregroundColor(.primary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
    .font(.headline.bold())
    .foregroundColor(.secondary)
  }
}

private struct MediaStatCard: View {
  let statistic: Statistic?
  let unavailableValueText: String

  var body: some View {
    HStack(spacing: 20) {
      MiniStat(
        title: "电影",
        value: statistic.map { String($0.movie_count) } ?? unavailableValueText,
        icon: AppSymbol.movie
      )
        .frame(maxWidth: .infinity)
      MiniStat(
        title: "电视剧",
        value: statistic.map { String($0.tv_count) } ?? unavailableValueText,
        icon: AppSymbol.tv
      )
        .frame(maxWidth: .infinity)
      MiniStat(
        title: "剧集",
        value: statistic.map { StatusView.episodeCountText($0.episode_count) }
          ?? unavailableValueText,
        icon: AppSymbol.episodes
      )
        .frame(maxWidth: .infinity)
    }
    .padding()
    .background(Color.white.opacity(0.1))
    .cornerRadius(20)
  }
}

private struct DownloaderCard: View {
  let info: DownloaderInfo?
  let unavailableValueText: String

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label("下载", systemImage: AppSymbol.downloads)
        Spacer()
        Text(info.map { "\(Int64($0.download_speed).formattedBytes())/s" }
          ?? unavailableValueText)
      }
      HStack {
        Label("上传", systemImage: AppSymbol.uploads)
        Spacer()
        Text(info.map { "\(Int64($0.upload_speed).formattedBytes())/s" }
          ?? unavailableValueText)
      }
      HStack {
        Label("总量", systemImage: AppSymbol.transferTotal)
          .lineLimit(1)
        Spacer()
        Text(info.map {
          "↑ \(Int64($0.upload_size).formattedBytes()) / ↓ \(Int64($0.download_size).formattedBytes())"
        } ?? unavailableValueText)
        .lineLimit(1)
      }
    }
    .font(.callout)
    .foregroundColor(.secondary)
    .padding()
    .frame(maxWidth: .infinity)
    .background(Color.white.opacity(0.1))
    .cornerRadius(20)
  }
}

private struct StorageView: View {
  let storage: Storage?
  let downloader: DownloaderInfo?
  let unavailableValueText: String

  var body: some View {
    VStack(alignment: .leading, spacing: 24) {
      HStack {
        Text("存储空间已用")
        Spacer()
        Text(storage.map {
          "\(Int64($0.used_storage).formattedBytes()) / \(Int64($0.total_storage).formattedBytes())"
        } ?? unavailableValueText)
          .lineLimit(1)
      }
      ProgressView(value: storage?.percent ?? 0)
        .progressViewStyle(LinearProgressViewStyle())
        .accessibilityHidden(storage == nil)
      HStack {
        Text("下载器剩余空间")
        Spacer()
        Text(downloader.map { Int64($0.free_space).formattedBytes() }
          ?? unavailableValueText)
          .lineLimit(1)
      }
    }
    .font(.callout)
    .foregroundColor(.secondary)
    .padding()
    .frame(maxWidth: .infinity)
    .background(Color.white.opacity(0.1))
    .cornerRadius(20)
  }
}
