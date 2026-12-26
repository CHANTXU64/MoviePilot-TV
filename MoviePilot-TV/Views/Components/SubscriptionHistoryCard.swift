import SwiftUI

/// 「历史」里的一张卡：样子和订阅卡一样，左下角写还在下载还是已完成。内容没变时直接跳过。
struct SubscriptionHistoryCard: View, Equatable {
  let card: SubscriptionCardItem
  /// 右上角标出是谁订的；空表示不标。
  let subscriber: SubscriberBadge?
  let itemIndex: Int
  let itemCount: Int
  let imageConfigurationIdentity: String
  let canViewDetails: Bool
  let canSubscribe: Bool
  /// 默认进 TMDB 详情时，另给一个打开原来源详情的入口。
  let sourceDetailTitle: String?
  /// 前一张被删掉后，焦点要落到这张上。
  let takesFocus: Bool
  /// 正在问要不要删这一条。
  let isConfirmingDeletion: Bool
  let onOpen: () -> Void
  let onViewDetail: () -> Void
  let onViewSourceDetail: () -> Void
  let onResubscribe: () -> Void
  let onDelete: () -> Void
  let onFocus: (Bool) -> Void

  @EnvironmentObject private var apiService: APIService
  @FocusState private var isFocused: Bool

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.card == rhs.card
      && lhs.subscriber == rhs.subscriber
      && lhs.itemIndex == rhs.itemIndex
      && lhs.itemCount == rhs.itemCount
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
      && lhs.canViewDetails == rhs.canViewDetails
      && lhs.canSubscribe == rhs.canSubscribe
      && lhs.sourceDetailTitle == rhs.sourceDetailTitle
      && lhs.takesFocus == rhs.takesFocus
      && lhs.isConfirmingDeletion == rhs.isConfirmingDeletion
  }

  var body: some View {
    MediaCard(
      title: card.subscribe.name,
      posterUrl: card.subscribe.imageURLs(using: apiService).poster,
      typeText: card.typeText,
      bottomLeftText: card.status.text(isMovie: card.isMovie),
      bottomLeftIcon: card.status.symbol,
      subscriber: subscriber,
      subTitleBelow: card.subtitle,
      action: onOpen,
      onFocus: onFocus
    )
    .focused($isFocused)
    .returnsFocus(afterAlert: isConfirmingDeletion)
    .compositingGroup()
    .contextMenu {
      SubscriptionDetailActions(
        canViewDetails: canViewDetails, sourceDetailTitle: sourceDetailTitle,
        onViewDetail: onViewDetail, onViewSourceDetail: onViewSourceDetail)
      if canSubscribe {
        // 试看的记录只有一集，照它重新订阅只会订到这一集。
        if !card.isTrial {
          Button(action: onResubscribe) {
            Label("重新订阅", systemImage: AppSymbol.subscribe)
          }
        }
        Divider()
        Button(role: .destructive, action: onDelete) {
          Label(SubscriptionHistoryDeletion.title, systemImage: AppSymbol.delete)
        }
      }
    }
    .onChange(of: takesFocus) { _, takesFocus in
      if takesFocus { isFocused = true }
    }
  }
}

extension View {
  /// 删除历史记录前的确认，卡片菜单和状态面板共用。
  func subscriptionHistoryDeletionAlert(
    _ target: Binding<SubscriptionCardItem?>, onConfirm: @escaping (SubscriptionCardItem) -> Void
  ) -> some View {
    alert(
      SubscriptionHistoryDeletion.title,
      isPresented: Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } }),
      presenting: target.wrappedValue
    ) { card in
      Button("取消", role: .cancel) {}
      Button(SubscriptionHistoryDeletion.title, role: .destructive) { onConfirm(card) }
    } message: { card in
      Text(SubscriptionHistoryDeletion.message(for: card))
    }
  }
}
