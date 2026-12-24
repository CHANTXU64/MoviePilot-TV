import SwiftUI

/// 设置页「试看订阅规则」：和订阅大面板同样的版式，右边是搜索和下载规则，左栏是说明和「保存」。
struct EpisodeTrialRuleSheet: View {
  @Environment(\.dismiss) private var dismiss
  @StateObject private var viewModel: EpisodeTrialRuleViewModel
  private let apiService: APIService
  @FocusState private var focusedField: SubscribeSettingField?
  @FocusState private var isSaveFocused: Bool
  #if DEBUG
    private var previewAutoAddTrialGroup = false
    @State private var didPreviewAutoAddTrialGroup = false
  #endif

  init(service: EpisodeTrialService, apiService: APIService) {
    self.apiService = apiService
    _viewModel = StateObject(wrappedValue: EpisodeTrialRuleViewModel(service: service, apiService: apiService))
  }

  #if DEBUG
    /// UI 预览：加载完选项后自动按一次「添加试看规则组」，用来展示添加中与添加失败。
    init(service: EpisodeTrialService, apiService: APIService, previewAutoAddTrialGroup: Bool) {
      self.apiService = apiService
      _viewModel = StateObject(wrappedValue: EpisodeTrialRuleViewModel(service: service, apiService: apiService))
      self.previewAutoAddTrialGroup = previewAutoAddTrialGroup
    }
  #endif

  var body: some View {
    SheetSettingsPanel(
      fields: EpisodeTrialRuleViewModel.fields,
      focusedField: $focusedField,
      helpText: focusedField?.help
    ) {
      VStack(alignment: .leading, spacing: 16) {
        Text("试看订阅规则")
          .font(.headline.bold())
        Text("试看一集时，临时订阅按这里的规则搜索和下载。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if let notice = trialGroupNotice {
          Text(notice)
            .font(.caption)
            .foregroundStyle(viewModel.addTrialGroupError != nil ? .red : .secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    } actions: {
      SheetRetryingMessage(
        message: viewModel.loadErrorMessage ?? viewModel.saveErrorMessage,
        isBusy: viewModel.isLoading,
        retry: viewModel.loadErrorMessage == nil ? nil : { Task { await viewModel.load() } }
      ) {
        isSaveFocused = true
      }
      if viewModel.selectsTrialGroup, case .missing = viewModel.trialGroupStatus {
        SheetActionButton(
          title: EpisodeTrialFilterProvisioning.Notice.addTitle, systemImage: AppSymbol.addFilterGroup,
          loadingTitle: "添加中", isLoading: viewModel.isAddingTrialGroup
        ) {
          Task {
            await viewModel.addTrialGroup()
            // 添加成功后按钮消失，焦点交给「保存」，不让它落空。
            if viewModel.trialGroupStatus == .present { isSaveFocused = true }
          }
        }
      }
      SheetActionButton(
        title: "保存", systemImage: AppSymbol.save, loadingTitle: "加载中", isLoading: viewModel.isLoading,
        focus: $isSaveFocused
      ) {
        if viewModel.save() { dismiss() }
      }
    } row: { field in
      SubscribeRuleFieldRow(
        field: field, subscribe: $viewModel.draft, options: viewModel.options,
        unspecifiedChoiceTitle: EpisodeTrialRuleViewModel.unspecifiedChoiceTitle)
    }
    .task { await viewModel.load() }
    #if DEBUG
      // 自动按一次「添加试看规则组」：用独立任务，面板重新求值或被重新呈现时不会把添加过程打断。
      .onAppear {
        guard previewAutoAddTrialGroup, !didPreviewAutoAddTrialGroup else { return }
        didPreviewAutoAddTrialGroup = true
        Task {
          // 预览直接打开面板，没有启动阶段读全局设置；不补这一步后端版本读不到，添加会直接判为不可用。
          _ = try? await apiService.fetchSettings()
          await viewModel.addTrialGroup()
        }
      }
    #endif
  }

  /// 只在选用了试看组时说明它的状态；没选时试看不用它，不必提。
  private var trialGroupNotice: String? {
    guard viewModel.selectsTrialGroup else { return nil }
    if let error = viewModel.addTrialGroupError { return error }
    let others = viewModel.selectsOtherGroups
    switch viewModel.trialGroupStatus {
    case .present: return EpisodeTrialFilterProvisioning.Notice.present
    case .missing(let wasDeleted):
      return wasDeleted
        ? EpisodeTrialFilterProvisioning.Notice.deleted(hasOtherGroups: others)
        : EpisodeTrialFilterProvisioning.Notice.missing(hasOtherGroups: others)
    case nil: return nil
    }
  }
}
