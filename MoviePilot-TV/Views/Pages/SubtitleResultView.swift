import Flow
import SwiftUI

struct SubtitleResultsBody<Header: View>: View {
  @ObservedObject var search: SubtitleSearchSession
  let imageLifecycle: PageImageLifecycle
  private let header: Header
  private let onCancel: (() -> Void)?
  /// 视图被移出时是否停搜。搜索页按范围切换只会移出本视图，搜索本身要继续跑，
  /// 停搜由页面自己按「离开搜索 Tab / 整个页面离场」触发。
  private let stopsSearchOnDisappear: Bool
  /// 加载中、空结果也把标题放进滚动区，和有结果时同一个位置。
  /// 搜索页用：系统搜索页只推动内容里的滚动区，各状态布局不一样时，切换状态标题会上下跳。
  private let headerScrollsWithContent: Bool
  @State private var downloadTarget: SubtitleDownloadViewModel?

  init(
    search: SubtitleSearchSession,
    imageLifecycle: PageImageLifecycle,
    onCancel: (() -> Void)? = nil,
    stopsSearchOnDisappear: Bool = true,
    headerScrollsWithContent: Bool = false,
    @ViewBuilder header: () -> Header
  ) {
    self.search = search
    self.imageLifecycle = imageLifecycle
    self.onCancel = onCancel
    self.stopsSearchOnDisappear = stopsSearchOnDisappear
    self.headerScrollsWithContent = headerScrollsWithContent
    self.header = header()
  }

  var body: some View {
    Group {
      if search.showsLoading {
        loadingContent
      } else if search.rows.isEmpty {
        emptyContent
      } else {
        resultsContent
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .focusSection()
    .sheet(item: Binding(
      get: { downloadTarget },
      set: { target in
        if target == nil { downloadTarget?.close() }
        downloadTarget = target
      }
    )) { target in
      SubtitleDownloadSheet(viewModel: target)
    }
    .onAppear { imageLifecycle.registerStackObserver(search) }
    .onDisappear {
      imageLifecycle.unregisterStackObserver(search)
      // 搜索页按范围切换只会把本视图换下去，搜索本身要继续跑；停搜交给页面级生命周期。
      if stopsSearchOnDisappear { search.deactivate() }
    }
    .id(ObjectIdentifier(search))
  }

  @ViewBuilder
  private var emptyStateView: some View {
    if search.showsEmptyState {
      EmptyDataView(
        title: search.emptyStateTitle,
        systemImage: AppSymbol.searchSubtitles,
        description: search.errorMessage,
        actionTitle: search.canRestart ? "重新搜索" : nil,
        action: { search.restart() }
      )
    }
  }

  @ViewBuilder
  private var emptyContent: some View {
    if headerScrollsWithContent {
      ScrollView(.vertical) {
        VStack(spacing: 24) {
          header
          emptyStateView
            .padding(.top, 40)
            .frame(maxWidth: .infinity)
            .focusSection()
        }
      }
    } else {
      VStack(spacing: 24) {
        header
        GeometryReader { geometry in
          ScrollView(.vertical) {
            Group { emptyStateView }
              .frame(maxWidth: .infinity, minHeight: geometry.size.height)
              .focusSection()
          }
        }
      }
    }
  }

  private var loadingDetails: some View {
    VStack(spacing: 20) {
      ProgressView {
        Text(search.progressText)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.horizontal, 40)
      if search.progress > 0 {
        ProgressView(value: search.progress, total: 100)
          .progressViewStyle(.linear)
          .frame(width: 360)
      }
      Text(search.receivedSummary)
        .font(.caption)
        .foregroundColor(.secondary)
      if let loadingAction {
        Button(loadingAction.title, action: loadingAction.perform)
          .claimsInitialFocus()
      }
    }
  }

  @ViewBuilder
  private var loadingContent: some View {
    if headerScrollsWithContent {
      ScrollView(.vertical) {
        VStack(spacing: 20) {
          header
          loadingDetails
            .padding(.top, 40)
            .frame(maxWidth: .infinity)
            .focusSection()
        }
      }
    } else {
      VStack(spacing: 20) {
        header
        // 焦点区域不含标题，从偏离中线的搜索类型按钮下移也能进入。
        VStack(spacing: 20) {
          Spacer()
          loadingDetails
          Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
      }
    }
  }

  private var loadingAction: (title: String, perform: () -> Void)? {
    if search.canStopAndView {
      return (SubtitleSearchSession.loadingButtonTitle(canStopAndView: true), { search.stopAndView() })
    }
    guard let onCancel else { return nil }
    return (SubtitleSearchSession.loadingButtonTitle(canStopAndView: false), onCancel)
  }

  private var resultsContent: some View {
    ScrollView(.vertical) {
      VStack(spacing: 24) {
        header
        if let error = search.errorMessage {
          Text(error).font(.caption).foregroundColor(.orange)
        }
        HStack(spacing: 24) {
          TorrentResultCount(count: search.rows.count, unit: "个字幕")
          if search.canRestart {
            Button("重新搜索") { search.restart() }
              .disabled(downloadTarget != nil)
              .claimsInitialFocus()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        TorrentResultsGrid(
          items: search.rows, alignment: .top, claimsFirstResult: !search.canRestart && search.canDownload
        ) { row in
          SubtitleResultCard(
            subtitle: row.subtitle,
            downloaded: row.subtitle.enclosure.map {
              search.downloadedEnclosures.contains($0)
            } ?? false,
            showsIncompleteMatch: search.showsIncompleteMatch
          ) {
            downloadTarget = search.downloadModel(for: row.subtitle)
          }
          .disabled(!search.canDownload)
        }
      }
    }
  }

}

private struct SubtitleResultCard: View {
  let subtitle: SubtitleInfo
  let downloaded: Bool
  let showsIncompleteMatch: Bool
  let onSelect: () -> Void

  var body: some View {
    Button(action: onSelect) {
      cardContent
    }
    .buttonStyle(TextCardButtonStyle(emphasizesFocus: true))
  }

  private var cardContent: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 12) {
        Text(subtitle.displayTitle)
          .font(.headline)
          .bold()
          .lineLimit(2)
          .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        if let season = MediaIdentifier.normalizedString(subtitle.season_episode) {
          Text(season.formattedSeasonEpisode(compact: true))
            .font(.caption2)
            .bold()
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
              RoundedRectangle(cornerRadius: 6)
                .fill(.secondary.opacity(0.2))
            )
        }
      }

      if showsIncompleteMatch {
        Text("未完成匹配")
          .font(.caption2)
          .foregroundColor(.secondary)
      }

      if let description = MediaIdentifier.normalizedString(subtitle.description) {
        Text(description)
          .font(.caption)
          .foregroundColor(.secondary)
          .lineLimit(2)
      }

      HStack {
        HStack(spacing: 15) {
          if let size = subtitle.sizeInBytes, size > 0 {
            Text(size.formattedBytes())
              .accessibilityLabel("文件大小 \(size.formattedBytes())")
          }
          if let elapsed = MediaIdentifier.normalizedString(subtitle.date_elapsed)
            ?? MediaIdentifier.normalizedString(subtitle.pubdate) {
            if (subtitle.sizeInBytes ?? 0) > 0 { Text("•").accessibilityHidden(true) }
            Text(elapsed.toRelativeDateString())
              .accessibilityLabel("发布时间 \(elapsed.toRelativeDateString())")
          }
        }
        Spacer(minLength: 12)
        if let grabs = subtitle.grabs {
          Label("\(grabs) 次", systemImage: AppSymbol.downloads)
            .accessibilityLabel("下载 \(grabs) 次")
            .fixedSize()
        }
      }
      .multilineTextAlignment(.leading)
      .font(.caption2)
      .foregroundColor(.secondary)

      Divider()
        .background(Color.primary)
        .padding(.vertical, 4)

      HFlow(itemSpacing: 20, rowSpacing: 8) {
        if let site = MediaIdentifier.normalizedString(subtitle.site_name) {
          TorrentCardTag(text: site)
        }
        if let language = MediaIdentifier.normalizedString(subtitle.language) {
          TorrentCardTag(text: language)
        }
        if downloaded {
          TorrentCardTag(text: "已下载")
        }
      }
      .font(.caption2)
      .foregroundColor(.secondary)
    }
    .padding(20)
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }
}

struct SubtitleResultView: View {
  @ObservedObject private var apiService: APIService
  @Environment(\.dismiss) private var dismiss
  @StateObject private var search: SubtitleSearchSession
  @ObservedObject var imageLifecycle: PageImageLifecycle
  private let mediaInfo: MediaInfo?

  init(apiService: APIService, request: SubtitleSearchRequest, imageLifecycle: PageImageLifecycle) {
    self.apiService = apiService
    self.mediaInfo = request.mediaInfo
    self.imageLifecycle = imageLifecycle
    _search = StateObject(wrappedValue: SubtitleSearchSession(request: request, apiService: apiService))
  }

  var body: some View {
    SubtitleResultsBody(search: search, imageLifecycle: imageLifecycle, onCancel: {
      search.cancel()
      dismiss()
    }) {
      Text(search.request.navigationTitle)
        .font(.title2.bold())
        .foregroundColor(.secondary)
    }
    .background {
      SearchResultBackdrop(url: mediaInfo?.imageURLs(using: apiService).backdrop)
    }
    // 详情页搜索菜单直接打开本页时，焦点不能留在 Tab 栏上：由当前显示的「取消」「重新搜索」等认领首个焦点。
    .providesInitialFocusClaim()
    .task { search.start() }
  }
}
