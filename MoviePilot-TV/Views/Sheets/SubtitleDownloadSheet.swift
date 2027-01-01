import SwiftUI

/// 下载字幕：快速确认面板，版式与「添加下载」一致。
///
/// 左栏是这条字幕的信息（标题、描述，季集 / 大小 / 发布时间 / 下载次数 / 语言 / 站点），
/// 右栏是保存路径、媒体来源、媒体 ID 和「下载」。字幕必须对应到一部媒体才能下载，
/// 所以来源和 ID 一直显示；从媒体页搜索时已带入，打开时焦点默认在「下载」上。
/// 下载成功后右栏换成结果和下一步说明，不再自动关闭。
/// 关闭交给 Menu 键或「关闭」按钮，不放「取消」；关闭时由打开它的页面收尾（见 `SubtitleResultView`）。
struct SubtitleDownloadSheet: View {
  @ObservedObject var viewModel: SubtitleDownloadViewModel
  @StateObject private var sources: MediaSourceOptionsModel

  init(viewModel: SubtitleDownloadViewModel) {
    self.viewModel = viewModel
    _sources = StateObject(wrappedValue: MediaSourceOptionsModel(apiService: viewModel.apiService))
  }
  @FocusState private var isConfirmFocused: Bool
  /// 成功态的「关闭」按钮单独管焦点：原来的「下载」按钮已经不在，复用同一个绑定不一定能把焦点挪过去。
  @FocusState private var isCompletionFocused: Bool

  var body: some View {
    // 左栏是字幕信息（不可聚焦），右栏是设置和「下载」；下载成功后右栏换成成功提示。
    SheetQuickPanel {
      header
    } controls: {
      if viewModel.state == .completed {
        completionControls
      } else {
        editingControls
      }
    }
    // 已带入媒体 ID 时直接确认；没带入时「下载」不可用，焦点落在第一项设置上。
    .defaultFocus($isConfirmFocused, true)
    .task { await viewModel.loadDirectories() }
    .task { await sources.load() }
    .cancelOnExternalNavigation()
  }

  // MARK: - 右栏

  @ViewBuilder
  private var editingControls: some View {
    // 行与行留出间距：聚焦的行会放大，贴在一起会压住相邻行。
    VStack(spacing: 18) {
      SheetPicker(
        title: "保存路径",
        selection: Binding(get: { viewModel.selectedSavePath }, set: viewModel.selectSavePath),
        options: [PickerOption<String?>(title: "自动", value: nil)]
          + viewModel.savePathOptions.map { PickerOption(title: $0.title, value: Optional($0.value)) },
        unavailableMessage: viewModel.isLoadingDirectories ? "正在加载…" : nil
      )

      SheetPicker(
        title: "媒体来源",
        selection: Binding(get: { viewModel.mediaSource }, set: viewModel.selectSource),
        options: sources.options(including: viewModel.mediaSource).map {
          PickerOption(title: $0.title, value: $0.source)
        }
      )

      ManualMediaIdField(
        source: viewModel.mediaSource, sourceTitle: sources.title(for: viewModel.mediaSource),
        isInline: true, mediaId: $viewModel.mediaId
      ) { mediaId, _ in
        viewModel.mediaId = mediaId
      }
    }
    .disabled(!viewModel.canEdit)

    // 出错提示和其他面板一样放在主按钮上方。
    SheetRetryingMessage(
      message: viewModel.statusMessage,
      isBusy: viewModel.isLoadingDirectories || viewModel.isSubmitting,
      retry: viewModel.canRetryDirectories
        ? { Task { await viewModel.loadDirectories() } } : nil,
      spacingEdges: .top, spacing: 28
    ) {
      isConfirmFocused = true
    }

    // 登录失效或没有搜索权限时设置都不可用，「下载」变成「关闭」；收尾由打开它的页面做。
    SheetActionButton(
      title: "下载",
      systemImage: AppSymbol.download,
      loadingTitle: "下载中",
      isLoading: viewModel.isSubmitting,
      isDisabled: !viewModel.canSubmit && !viewModel.isSubmitting,
      closesSheet: viewModel.mustClose,
      focus: $isConfirmFocused
    ) {
      viewModel.submit()
    }
    .padding(.top, 28)
  }

  private var completionControls: some View {
    VStack(spacing: 0) {
      completionMessage
      SheetActionButton(
        title: "关闭", loadingTitle: "关闭", isLoading: false, closesSheet: true,
        focus: $isCompletionFocused
      ) {}
        .padding(.top, 28)
    }
    // 视图真正出现后再给「关闭」设焦点，比在 state 变化时同步赋值可靠。
    .onAppear { isCompletionFocused = true }
  }

  /// 成功提示两行：第一行说结果，第二行只说怎么让它出现在播放器里。
  /// 字号跟着 `SheetMessageBlock`（`SheetSettingsPanel.swift` 的提示块），换成对勾和左对齐。
  private var completionMessage: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Image(systemName: AppSymbol.success)
          .foregroundStyle(.green)
        Text("字幕已下载")
      }
      if let detail = viewModel.completionDetail {
        Text(detail)
          .foregroundStyle(.secondary)
          .lineLimit(2)
      }
    }
    .font(.caption)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  // MARK: - 字幕信息

  /// 取值和字幕卡一致，比卡片多显示几行。
  private var header: some View {
    let subtitle = viewModel.subtitle
    let seasonEpisode = MediaIdentifier.normalizedString(subtitle.season_episode)
    let published =
      MediaIdentifier.normalizedString(subtitle.date_elapsed)
      ?? MediaIdentifier.normalizedString(subtitle.pubdate)

    return SheetItemHeader(
      title: subtitle.displayTitle,
      subtitle: MediaIdentifier.normalizedString(subtitle.description)
    ) {
      if let seasonEpisode {
        SheetInfoTag(systemImage: AppSymbol.season, text: seasonEpisode.formattedSeasonEpisode())
      }
      if let size = subtitle.sizeInBytes, size > 0 {
        SheetInfoTag(systemImage: AppSymbol.size, text: size.formattedBytes())
      }
      if let published {
        SheetInfoTag(systemImage: AppSymbol.time, text: published.toRelativeDateString())
      }
      if let grabs = subtitle.grabs {
        SheetInfoTag(systemImage: AppSymbol.downloads, text: "\(grabs) 次下载")
      }
      if let language = MediaIdentifier.normalizedString(subtitle.language) {
        SheetInfoTag(systemImage: AppSymbol.language, text: language)
      }
      if let site = MediaIdentifier.normalizedString(subtitle.site_name) {
        SheetInfoTag(systemImage: AppSymbol.site, text: site)
      }
    }
  }
}
