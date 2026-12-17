import SwiftUI

struct SubscribeSheet: View {
  @Environment(\.dismiss) var dismiss
  @Environment(\.isPresented) private var isPresented
  @StateObject private var viewModel: SubscribeSheetViewModel
  @State private var hasAppeared = false
  @State private var costlyToken = CostlyModalToken()
  @State private var isSaveAttemptInFlight = false
  @State private var showingIdentityResetConfirmation = false
  @State private var saveVersion: BackendVersion = .unknown

  var onSave: ((Subscribe) -> Void)?

  init(
    apiService: APIService,
    subscribe: Subscribe,
    isNewSubscription: Bool = false,
    origin: SubscriptionWriteTarget.Origin? = nil,
    onSave: ((Subscribe) -> Void)? = nil
  ) {
    _viewModel = StateObject(
      wrappedValue: SubscribeSheetViewModel(
        subscribe: subscribe,
        isNewSubscription: isNewSubscription, apiService: apiService, origin: origin
      ))
    self.onSave = onSave
  }

  init(
    apiService: APIService,
    subscribe: Subscribe,
    isNewSubscription: Bool = false,
    onSave: @escaping () -> Void
  ) {
    _viewModel = StateObject(
      wrappedValue: SubscribeSheetViewModel(
        subscribe: subscribe,
        isNewSubscription: isNewSubscription, apiService: apiService
      ))
    self.onSave = { _ in onSave() }
  }

  /// 新增和编辑都用 `SubscribePanel`：新增先是快速面板，编辑直接是大面板。
  var body: some View {
    let confirmation = SubscribeIdentityResetConfirmation.text(for: saveVersion)
    SubscribePanel(
      viewModel: viewModel,
      isSaving: isSaveAttemptInFlight,
      onSubscribe: attemptSave
    )
    .alert(
      confirmation.title,
      isPresented: $showingIdentityResetConfirmation
    ) {
      Button(SubscribeIdentityResetConfirmation.cancelButtonTitle, role: .cancel) {
        showingIdentityResetConfirmation = false
      }
      Button(SubscribeIdentityResetConfirmation.confirmButtonTitle, role: .destructive) {
        showingIdentityResetConfirmation = false
        performSave()
      }
    } message: {
      Text(confirmation.message)
    }
    .episodeTrialNotice(
      isPresented: Binding(
        get: { viewModel.isHeldByEpisodeTrial },
        set: { isPresented in
          guard !isPresented, viewModel.isHeldByEpisodeTrial else { return }
          viewModel.acknowledgeEpisodeTrialHold()
          dismiss()
        }
      ),
      context: .subscribe, isCancelling: viewModel.isHeldTrialCancelling, canCancel: viewModel.canCancelEpisodeTrial
    ) {
      viewModel.cancelEpisodeTrialAndContinue()
    }
    .onAppear {
      guard !hasAppeared else { return }
      hasAppeared = true
      Task {
        await viewModel.loadData()
      }
    }
    .cancelOnExternalNavigation()
    // 用 isPresented 注册贵弹窗令牌：退后台不变；令牌由 @State 持有，视图销毁即释放、
    // 登记自动失效，即使注销回调未触发也不残留。
    .onChange(of: isPresented, initial: true) { _, presented in
      if presented {
        CostlyModalPresentation.register(costlyToken)
      } else {
        CostlyModalPresentation.unregister(costlyToken)
      }
    }
    .onDisappear {
      let wasSaving = viewModel.isSaving
      Task {
        await viewModel.cancel(wasSavingOnDismiss: wasSaving)
      }
    }
  }

  private func attemptSave() {
    guard !isSaveAttemptInFlight else { return }
    // 弹窗文案和提交前复核共用点击时的版本，等待确认期间后台可能读到新版本。
    saveVersion = viewModel.saveVersion
    if viewModel.willResetSubscriptionProgressOnSave {
      showingIdentityResetConfirmation = true
      return
    }
    performSave()
  }

  private func performSave() {
    guard !isSaveAttemptInFlight else { return }
    isSaveAttemptInFlight = true
    Task {
      if await viewModel.save(from: saveVersion, onSave: onSave), viewModel.errorMessage == nil {
        dismiss()
        return
      }
      isSaveAttemptInFlight = false
    }
  }
}
