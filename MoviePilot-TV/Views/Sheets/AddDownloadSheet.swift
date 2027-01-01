import SwiftUI

/// 添加下载：快速确认面板。
///
/// 左栏是这条资源的信息（种子标题、副标题，季集 / 大小 / 发布时间 / 做种 / 站点），
/// 右栏默认聚焦「下载」。关联结果有误时可以单独打开媒体选择面板。
/// 关闭交给 Menu 键，不放「取消」按钮。
/// 不放导航栈：tvOS 26 起 sheet 按内容宽高显示；tvOS 18 的 sheet 是全屏，内容居中。
struct AddDownloadSheet: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var apiService: APIService
  @StateObject private var viewModel: AddDownloadViewModel
  @StateObject private var sources: MediaSourceOptionsModel
  @FocusState private var isConfirmFocused: Bool
  @State private var editingMedia = false
  /// 资源识别结果，只用于展示副标题和季集，与资源卡取值一致。
  private let meta: MetaInfo?

  init(apiService: APIService, torrent: TorrentInfo, media: MediaInfo? = nil, meta: MetaInfo? = nil) {
    self.init(apiService: apiService, meta: meta) {
      AddDownloadViewModel(torrent: torrent, media: media, apiService: $0)
    }
  }

  init(
    apiService: APIService, meta: MetaInfo? = nil,
    makeViewModel: @escaping (APIService) -> AddDownloadViewModel
  ) {
    self.meta = meta
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: makeViewModel(apiService))
    _sources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: apiService))
  }

  var body: some View {
    // 不单独显示加载页：系统 sheet 换尺寸没有动画，加载页和面板来回切会闪。
    // 一打开就是最终尺寸的面板，加载中只让「下载」显示「加载中」。
    panel
    // 下载可能在面板关闭后才完成。成功回调只在发起下载的面板显示期间有效。
    .onAppear { viewModel.onSuccess = { [dismiss] in dismiss() } }
    .onDisappear { viewModel.onSuccess = nil }
    .task {
      await viewModel.loadData()
    }
    .task { if viewModel.canEditVideoIdentity || viewModel.canReplaceMedia { await sources.load() } }
    .sheet(isPresented: $editingMedia) {
      DownloadMediaEditor(model: viewModel, sources: sources)
    }
    .cancelOnExternalNavigation()
    .alert(
      "无法识别媒体信息",
      isPresented: Binding(
        get: { viewModel.isShowingUnrecognizedConfirmation },
        set: { presented in
          // 按钮已收起弹窗时，系统仍会写回 false，避免在视图更新期间重复发布。
          if presented != viewModel.isShowingUnrecognizedConfirmation {
            viewModel.isShowingUnrecognizedConfirmation = presented
          }
        }
      )
    ) {
      Button("取消", role: .cancel) {
        viewModel.cancelUnrecognizedDownload()
      }
      Button("继续下载") {
        // 同步取走待确认请求，避免弹窗关闭触发的清理先跑，把这次确认吞掉。
        viewModel.confirmUnrecognizedDownload()
      }
    } message: {
      Text(AddDownloadViewModel.unrecognizedConfirmationMessage)
    }
    .onChange(of: viewModel.isShowingUnrecognizedConfirmation) { _, isShowing in
      // 系统用 Menu 关掉弹窗时不走按钮回调，这里补一次清理。
      if !isShowing { viewModel.dismissedUnrecognizedConfirmation() }
    }
  }

  private var panel: some View {
    // 左栏是资源信息（不可聚焦），右栏是设置和「下载」。
    SheetQuickPanel {
      header
    } controls: {
      // 行与行留出间距：聚焦的行会放大，贴在一起会压住相邻行。
      VStack(spacing: 18) {
        SheetPicker(
          title: "下载器",
          selection: Binding(
            get: { viewModel.selectedDownloader ?? "" },
            set: { viewModel.selectedDownloader = $0.isEmpty ? nil : $0 }
          ),
          options: [PickerOption(title: "自动", value: "")]
            + viewModel.downloaders.map {
              PickerOption(title: $0.name, value: $0.name)
            },
          unavailableMessage: settingsUnavailableMessage
        )

        SheetPicker(
          title: "保存路径",
          selection: Binding(
            get: { viewModel.selectedDirectory ?? "" },
            set: { viewModel.selectedDirectory = $0.isEmpty ? nil : $0 }
          ),
          options: [PickerOption(title: "自动", value: "")]
            + viewModel.directoryOptions,
          unavailableMessage: settingsUnavailableMessage
        )

        if let media = viewModel.media {
          LabeledContent("关联媒体", value: media.resourceSearchTitle ?? "未提供片名")
            .lineLimit(2)
          if let identity = media.identity {
            let source = MediaSearchSource(rawValue: identity.source)?.title ?? identity.source
            LabeledContent("\(source) ID", value: identity.mediaId)
              .lineLimit(2)
              .truncationMode(.middle)
          }
          if viewModel.canReplaceMedia {
            Button("更换关联媒体") { editingMedia = true }
              .disabled(viewModel.isSubmitting)
            if viewModel.replacement != nil {
              Button("恢复原关联") { viewModel.restoreMedia() }
                .disabled(viewModel.isSubmitting)
            }
          }
        } else if viewModel.canEditVideoIdentity {
          SheetPicker(
            title: "媒体类型",
            selection: $viewModel.mediaType,
            options: [
              PickerOption(title: "自动", value: ""),
              PickerOption(title: "电影", value: "电影"),
              PickerOption(title: "电视剧", value: "电视剧"),
            ],
            unavailableMessage: viewModel.isSubmitting ? "正在添加…" : nil
          )
        }

        // 影视类型为「自动」但已带入 ID 时照样显示，提交的值不能藏起来。
        if viewModel.showsManualMediaFields {
          SheetPicker(
            title: "媒体来源",
            selection: Binding(get: { viewModel.mediaSource }, set: viewModel.selectMediaSource),
            options: sources.options(including: viewModel.mediaSource).map {
              PickerOption(title: $0.title, value: $0.source)
            },
            unavailableMessage: viewModel.isSubmitting ? "正在添加…" : nil
          )

          ManualMediaIdField(
            source: viewModel.mediaSource, sourceTitle: sources.title(for: viewModel.mediaSource),
            isInline: true, mediaId: $viewModel.mediaId
          ) { mediaId, media in
            viewModel.selectManualMedia(media, mediaId: mediaId)
          }
          .disabled(viewModel.isSubmitting)
        }
      }

      // 出错提示和其他面板一样放在主按钮上方。
      SheetRetryingMessage(
        message: statusMessage,
        isBusy: viewModel.isLoading || viewModel.isSubmitting,
        retry: viewModel.loadErrorMessage == nil
          ? nil : { Task { await viewModel.loadData() } },
        spacingEdges: .top, spacing: 28
      ) {
        isConfirmFocused = true
      }

      SheetActionButton(
        title: "下载",
        systemImage: AppSymbol.download,
        loadingTitle: viewModel.isLoading ? "加载中" : "添加中",
        isLoading: viewModel.isSubmitting || viewModel.isLoading,
        isDisabled: viewModel.loadErrorMessage != nil || !apiService.accessPolicy.canAddDownload
          || !viewModel.isMediaIdValid,
        focus: $isConfirmFocused
      ) {
        guard apiService.accessPolicy.canAddDownload else { return }
        Task {
          await viewModel.addDownload()
        }
      }
      .padding(.top, 28)
    }
    .defaultFocus($isConfirmFocused, true)
  }

  /// 加载失败优先，其次是媒体 ID 格式不对，最后是添加失败的原因。
  private var statusMessage: String? {
    viewModel.loadErrorMessage
      ?? (viewModel.isMediaIdValid ? nil : MediaSearchSource.invalidManualIdMessage)
      ?? viewModel.errorMessage
  }

  /// 提交期间封住会影响请求体的设置：待确认的那份请求必须还是用户看到的那一份。
  private var settingsUnavailableMessage: String? {
    viewModel.isSubmitting ? "正在添加…" : (viewModel.isLoading ? "正在加载…" : nil)
  }

  // MARK: - 资源信息

  /// 标题是种子标题，下面是副标题（取值和资源卡一致：识别副标题 → 种子描述）；比卡片多显示几行。
  private var header: some View {
    let torrent = viewModel.torrent
    let seasonEpisode = MediaIdentifier.normalizedString(meta?.season_episode)

    return SheetItemHeader(
      title: MediaIdentifier.normalizedString(torrent.title) ?? "未知",
      subtitle: TorrentCard.descriptionText(meta: meta, torrent: torrent)
    ) {
      if let seasonEpisode {
        SheetInfoTag(systemImage: AppSymbol.season, text: seasonEpisode.formattedSeasonEpisode())
      }
      SheetInfoTag(systemImage: AppSymbol.size, text: torrent.size.formattedBytes())
      if let pubdate = MediaIdentifier.normalizedString(torrent.pubdate) {
        SheetInfoTag(systemImage: AppSymbol.time, text: pubdate.toRelativeDateString())
      }
      if torrent.hit_and_run == true {
        SheetInfoTag(systemImage: AppSymbol.uploads, text: "需保种 (H&R)", tint: .orange)
      }
      if let remaining = torrent.promotionTimeLabel {
        SheetInfoTag(systemImage: AppSymbol.time, text: remaining)
      }
      if let seeders = torrent.seeders {
        SheetInfoTag(
          systemImage: AppSymbol.uploads, text: "\(seeders) 做种",
          tint: seeders <= 5 ? .orange : .green)
      }
      if let peers = torrent.peers {
        SheetInfoTag(systemImage: AppSymbol.downloads, text: "\(peers) 下载")
      }
      if let site = MediaIdentifier.normalizedString(torrent.site_name) {
        SheetInfoTag(systemImage: AppSymbol.site, text: site)
      }
    }
  }
}

private struct DownloadMediaEditor: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var model: AddDownloadViewModel
  @ObservedObject var sources: MediaSourceOptionsModel
  @State private var source: MediaSearchSource
  @State private var mediaID: String
  @State private var type: String
  @State private var lookup: Task<Void, Never>?
  @State private var message: String?

  init(model: AddDownloadViewModel, sources: MediaSourceOptionsModel) {
    self.model = model
    self.sources = sources
    let identity = model.media?.identity
    _source = State(initialValue: MediaSearchSource(videoSource: identity?.source) ?? model.mediaSource)
    _mediaID = State(initialValue: identity?.mediaId ?? "")
    _type = State(initialValue: ManualMediaSelection.typeName(from: model.media?.type) ?? "电影")
  }

  var body: some View {
    SheetCompactPanel {
      VStack(alignment: .leading, spacing: 18) {
        Text("更换关联媒体").font(.headline)
        Text("按片名搜索或输入编号，返回下载面板核对后再下载。")
          .font(.caption).foregroundStyle(.secondary)
        Group {
          SheetPicker(title: "媒体类型", selection: $type,
            options: ["电影", "电视剧"].map { PickerOption(title: $0, value: $0) })
          SheetPicker(title: "媒体来源", selection: Binding(get: { source }, set: {
            if source != $0 { source = $0; mediaID = ""; message = nil }
          }), options: sources.options(including: source).map { PickerOption(title: $0.title, value: $0.source) })
          ManualMediaIdField(source: source, sourceTitle: sources.title(for: source), isInline: true,
            mediaId: $mediaID) { id, media in
              mediaID = id
              if let selected = ManualMediaSelection.typeName(for: media) { type = selected }
            }
        }
        .disabled(lookup != nil)
        if let message { SheetMessageBlock(message: message) }
        SheetActionButton(title: "确认关联", loadingTitle: "正在核对", isLoading: lookup != nil,
          isDisabled: MediaIdentifier.normalizedString(mediaID) == nil) {
          guard lookup == nil else { return }
          message = nil
          lookup = Task {
            defer { lookup = nil }
            do {
              try await model.replaceMedia(source: source, id: mediaID, type: type)
              dismiss()
            } catch is CancellationError {
            } catch let reason as AddDownloadViewModel.ReplacementError {
              message = reason.rawValue
            } catch {
              message = APIError.readFailureText(error, fallback: "无法读取所选媒体，请核对编号。")
            }
          }
        }
      }
    }
    .onDisappear { lookup?.cancel() }
    .cancelOnExternalNavigation()
  }
}
