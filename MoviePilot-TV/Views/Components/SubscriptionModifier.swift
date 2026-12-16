import SwiftUI

struct MediaSubscriptionModifier: ViewModifier {
  @EnvironmentObject private var apiService: APIService
  @Binding var sheetSubscribe: Subscribe?
  @Binding var tvSubscribeRequest: SubscribeSeasonRequest?
  @ObservedObject var handler: SubscriptionHandler
  @EnvironmentObject private var notificationManager: NotificationManager
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator

  func body(content: Content) -> some View {
    content
      .sheet(item: $handler.forkSheetRequest) { [handler] share in
        ForkSubscribeSheet(
          share: share,
          onFork: { [handler] newSubId in
            Task { await handler.fetchSubscriptionAndShowEditor(subId: newSubId) }
          },
          subscriptionHandler: handler
        )
      }
      .sheet(item: $sheetSubscribe) { subscribe in
        SubscribeSheet(
          apiService: apiService,
          subscribe: subscribe,
          isNewSubscription: handler.sheetIsNewSubscription,
          onSave: { saved in
            handler.updatePreloadedSubscription(afterSaving: saved, requested: subscribe)
          }
        )
      }
      .onChange(of: tvSubscribeRequest) { _, newValue in
        if let request = newValue {
          navigationCoordinator.push(request)
          tvSubscribeRequest = nil
        }
      }
      .onChange(of: handler.notificationSerial) { _, _ in
        guard !handler.notificationMessage.isEmpty else { return }
        notificationManager.show(message: handler.notificationMessage, type: handler.notificationType)
      }
      .alert(
        SubscriptionCancelConfirmation.title,
        isPresented: Binding(
          get: { handler.unsubscribeConfirmationMessage != nil },
          set: { if !$0 { handler.dismissUnsubscribeConfirmation() } }
        )
      ) {
        Button("取消", role: .cancel) {
          handler.dismissUnsubscribeConfirmation()
        }
        Button(SubscriptionCancelConfirmation.confirmButtonTitle, role: .destructive) {
          handler.confirmUnsubscribe()
        }
      } message: {
        Text(handler.unsubscribeConfirmationMessage ?? "")
      }
  }
}

extension View {
  /// 添加媒体订阅相关的弹窗（使用 SubscriptionHandler）
  func mediaSubscriptionAlerts(using handler: SubscriptionHandler) -> some View {
    modifier(
      MediaSubscriptionModifier(
        sheetSubscribe: Binding(
          get: { handler.sheetSubscribe },
          set: { handler.sheetSubscribe = $0 }
        ),
        tvSubscribeRequest: Binding(
          get: { handler.tvSubscribeRequest },
          set: { handler.tvSubscribeRequest = $0 }
        ),
        handler: handler
      ))
  }
}
