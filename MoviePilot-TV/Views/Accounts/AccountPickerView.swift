import SwiftUI

/// 全屏的「选择账号」：没有当前账号、但这台 Apple TV 上还有账号时出现；打开「启动时选择账号」后，
/// 冷启动也先到这里。添加账号和重新登录在这一页里就地换成表单，按返回键回到账号列表。
struct AccountPickerView: View {
  private enum Route: Equatable {
    case choose
    case add
    case relogin(AccountSummary)
  }

  /// 列表先淡出，表单再淡入，两边的标题不会叠出重影。
  private static let fade = AnyTransition.asymmetric(
    insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.15)),
    removal: .opacity.animation(.easeOut(duration: 0.15)))

  let book: any AccountBook
  @State private var route: Route
  @State private var confirmation: AccountConfirmation?
  @FocusState private var focus: AccountPickerFocus?

  init(book: any AccountBook) {
    self.book = book
    // 一开始就停在要重新登录的账号上，不先露出账号列表再淡到表单。
    _route = State(initialValue: book.signInTarget.map(Route.relogin) ?? .choose)
  }

  var body: some View {
    ZStack { content }
      .onAppear {
        if book.signInTarget != nil { book.consumeSignInTarget() }
      }
      .onChange(of: focus) { previous, next in
        if previous != nil, next != nil { book.beganChoosingAccount() }
      }
  }

  @ViewBuilder
  private var content: some View {
    switch route {
    case .choose:
      chooser
        .transition(Self.fade)
    case .add:
      AccountSignInView(
        book: book,
        mode: .add(defaultServerURL: (book.lastUsedAccount ?? book.accounts.first)?.serverURL ?? ""),
        onCancel: { route = .choose },
        // 登录成功后由账号簿切换，根视图随即换掉这一页；留在表单上，不先闪回列表。
        onFinish: {})
        .transition(Self.fade)
    case .relogin(let account):
      AccountSignInView(
        book: book,
        mode: .relogin(account),
        secondaryAction: book.accounts.count > 1
          ? .init(title: "选择其他账号") { route = .choose }
          : .init(title: "添加账号") { route = .add },
        onCancel: { route = .choose },
        onFinish: {})
        .transition(Self.fade)
    }
  }

  private var chooser: some View {
    VStack(spacing: 90) {
      Text("选择账号")
        .font(.title2)
        .bold()

      // 放得下就居中排一行，放不下再横向滚动。
      ViewThatFits(in: .horizontal) {
        cards
          .padding(.horizontal, 80)
        ScrollView(.horizontal) {
          cards
            .padding(.horizontal, 80)
            .padding(.vertical, 40)
        }
        .scrollClipDisabled()
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .defaultFocus($focus, initialFocus)
    .accountConfirmationAlert($confirmation, book: book) { _ in
      DispatchQueue.main.async { focus = initialFocus }
    }
  }

  private var cards: some View {
    HStack(alignment: .top, spacing: 90) {
      ForEach(book.accounts) { account in
        AccountPickerCard(
          title: account.username,
          // 卡片窄，放不下地址加提示，需要登录时只显示提示。
          subtitle: account.needsSignIn ? "需要重新登录" : account.serverDisplayName,
          highlightsSubtitle: account.needsSignIn,
          focus: $focus,
          value: .account(account.id),
          action: { select(account) },
          onRemove: {
            book.beganChoosingAccount()
            confirmation = .remove(account)
          }
        ) {
          AccountAvatar(account: account, size: accountPickerArtworkSize)
            .accountSpinnerSpot(account.id)
        }
      }

      AccountPickerCard(
        title: "添加账号",
        subtitle: nil,
        highlightsSubtitle: false,
        focus: $focus,
        value: .add,
        action: {
          book.beganChoosingAccount()
          route = .add
        }
      ) {
        Circle()
          .fill(Color.white.opacity(0.12))
          .overlay {
            Image(systemName: AppSymbol.increase)
              .font(.system(size: 90, weight: .light))
              .foregroundStyle(.secondary)
          }
      }
    }
  }

  private var initialFocus: AccountPickerFocus {
    (book.lastUsedAccount ?? book.accounts.first).map { .account($0.id) } ?? .add
  }

  private func select(_ account: AccountSummary) {
    if let target = book.switchAccount(to: account.id) { route = .relogin(target) }
  }
}

private let accountPickerArtworkSize: CGFloat = 240

private enum AccountPickerFocus: Hashable {
  case account(AccountSummary.ID)
  case add
}

/// 圆形头像卡：聚焦外观和海报卡、人物卡一致（放大、阴影、聚焦增强白边）。
private struct AccountPickerCard<Artwork: View>: View {
  let title: String
  let subtitle: String?
  let highlightsSubtitle: Bool
  let focus: FocusState<AccountPickerFocus?>.Binding
  let value: AccountPickerFocus
  let action: () -> Void
  var onRemove: (() -> Void)?
  @ViewBuilder let artwork: () -> Artwork

  private var isFocused: Bool { focus.wrappedValue == value }
  private var size: CGFloat { accountPickerArtworkSize }

  var body: some View {
    VStack(spacing: 10) {
      Button(action: action) {
        artwork()
          .frame(width: size, height: size)
          .posterCardFocusLift(isFocused: isFocused, width: size, cornerRadius: size / 2)
      }
      .buttonStyle(PosterCardButtonStyle())
      .focusEffectDisabled()
      .focused(focus, equals: value)
      .modifier(AccountRemoveMenu(onRemove: onRemove))
      .accessibilityLabel(subtitle.map { "\(title)，\($0)" } ?? title)

      VStack(spacing: 4) {
        Text(title)
          .font(.callout.weight(.semibold))
          .foregroundStyle(isFocused ? .primary : .secondary)
        // 没有副标题时留一行空白，名字和其他卡对齐。
        Text(subtitle ?? " ")
          .font(.caption)
          .foregroundStyle(
            highlightsSubtitle
              ? AnyShapeStyle(Color.orange)
              : AnyShapeStyle(isFocused ? HierarchicalShapeStyle.secondary : .tertiary))
      }
      .lineLimit(1)
      .compositingGroup()
      .posterCardTitleLayout(isFocused: isFocused, width: size, imageSize: CGSize(width: size, height: size))
    }
    .posterCardFocusAnimation(isFocused: isFocused)
  }
}

private struct AccountRemoveMenu: ViewModifier {
  let onRemove: (() -> Void)?

  func body(content: Content) -> some View {
    if let onRemove {
      content.contextMenu {
        Button(role: .destructive, action: onRemove) {
          Label("移除账号", systemImage: AppSymbol.delete)
        }
      }
    } else {
      content
    }
  }
}
