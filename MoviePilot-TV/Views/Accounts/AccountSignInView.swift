import SwiftUI

/// 添加账号和重新登录共用的表单，布局同登录页。
///
/// 从设置页打开时盖在当前页面上，按返回键放弃；在选择账号页里就地替换，返回键回到账号列表。
/// 错误写在表单里：全局通知条在根视图上，会被盖住。
struct AccountSignInView: View {
  enum Mode: Equatable {
    /// 地址预填上次使用的服务器。
    case add(defaultServerURL: String)
    /// 地址固定，预填上次的登录名，允许在服务端改名后更正。
    case relogin(AccountSummary)
  }

  struct SecondaryAction {
    let title: String
    let perform: () -> Void
  }

  private enum Field: Hashable {
    case serverURL, username, password, submit
  }

  let book: any AccountBook
  /// 盖在主界面上时，填到一半不让主屏卡片打断。选择账号页里登录完正要接着打开那张卡片，不能算打断。
  var coversContent = true
  let mode: Mode
  /// 选择账号页重新登录时的「选择其他账号」「添加账号」；没有时显示「取消」。
  var secondaryAction: SecondaryAction?
  let onCancel: () -> Void
  /// 登录成功。账号簿随后切换账号，根视图会按新账号重建。
  let onFinish: () -> Void

  @State private var costlyToken = CostlyModalToken()
  @State private var serverURL = ""
  @State private var username = ""
  @State private var password = ""
  @State private var isLoading = false
  @State private var errorMessage: String?
  @State private var loginTask: Task<Void, Never>?
  /// 键盘收起后要去的地方，同登录页。
  @State private var pendingFocus: Field?
  @FocusState private var focusedField: Field?

  var body: some View {
    VStack(spacing: 40) {
      header

      VStack(spacing: 20) {
        if case .add = mode {
          TextField("服务器地址 (例如 http://192.168.1.5:3000)", text: $serverURL)
            .keyboardType(.URL)
            .focused($focusedField, equals: .serverURL)
        }

        TextField("用户名", text: $username)
          .textContentType(.username)
          .focused($focusedField, equals: .username)

        SecureField("密码", text: $password)
          .textContentType(.password)
          .focused($focusedField, equals: .password)

        if let errorMessage {
          Text(errorMessage)
            .font(.callout)
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }

        Button(action: submit) {
          HStack(spacing: 8) {
            // 同登录页：图标位常驻，加载时转圈就地替换图标，文字不左右挪。
            LoadingIcon(systemImage: AppSymbol.account, isLoading: isLoading)
            Text(isLoading ? "登录中" : "登录")
          }
          .frame(maxWidth: .infinity)
        }
        // 登录中保持可聚焦：tvOS 上聚焦元素变 disabled 会导致焦点跳走；重复点击由 submit 拦下。
        .disabled(!canSubmit)
        .focused($focusedField, equals: .submit)

        // tvOS 上模态的关闭按钮放在主内容里（HIG Modality）；没有其他去处时给「取消」，和返回键一样。
        let alternative = secondaryAction ?? SecondaryAction(title: "取消", perform: onCancel)
        Button {
          loginTask?.cancel()
          alternative.perform()
        } label: {
          Text(alternative.title)
            .frame(maxWidth: .infinity)
        }
      }
      .frame(width: 600)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .defaultFocus($focusedField, initialField)
    // 键盘用「下一项」连着填，收起后焦点会回到最先点开的输入框。填齐了就直接去登录。
    .onSubmit { if canSubmit { pendingFocus = .submit } }
    .background(PresentationReadyAction(isEnabled: pendingFocus != nil) {
      focusedField = pendingFocus
      pendingFocus = nil
    })
    .onAppear {
      if coversContent { CostlyModalPresentation.register(costlyToken) }
      prefill()
    }
    .onDisappear {
      CostlyModalPresentation.unregister(costlyToken)
      loginTask?.cancel()
    }
    .onExitCommand {
      loginTask?.cancel()
      onCancel()
    }
  }

  @ViewBuilder
  private var header: some View {
    switch mode {
    case .add:
      Text("添加账号")
        .font(.title2)
        .bold()
    case .relogin(let account):
      VStack(spacing: 0) {
        AccountAvatar(account: account, size: 150)
        Text(account.username)
          .font(.title3.bold())
          .lineLimit(1)
          .padding(.top, 30)
        Text(account.serverURL)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.top, 6)
        Text(account.signInMessage)
          .font(.callout)
          .foregroundStyle(.secondary)
          .padding(.top, 24)
      }
    }
  }

  private var initialField: Field {
    switch mode {
    case .add: .username
    case .relogin: .password
    }
  }

  private var canSubmit: Bool {
    switch mode {
    case .add:
      !serverURL.trimmingCharacters(in: .whitespaces).isEmpty && !username.isEmpty && !password.isEmpty
    case .relogin:
      !username.isEmpty && !password.isEmpty
    }
  }

  private func prefill() {
    switch mode {
    case .add(let url): if serverURL.isEmpty { serverURL = url }
    case .relogin(let account): if username.isEmpty { username = account.loginName }
    }
  }

  private func submit() {
    guard !isLoading, canSubmit else { return }
    isLoading = true
    errorMessage = nil
    let mode = mode
    let book = book
    let serverURL = serverURL
    let username = username
    let password = password
    loginTask = Task {
      defer { isLoading = false }
      do {
        switch mode {
        case .add:
          try await book.addAccount(serverURL: serverURL, username: username, password: password)
        case .relogin(let account):
          try await book.relogin(account, username: username, password: password)
        }
        guard !Task.isCancelled else { return }
        onFinish()
      } catch is CancellationError {
        return
      } catch {
        guard !Task.isCancelled else { return }
        errorMessage = LoginFailureMessage.text(for: error)
      }
    }
  }
}

/// 从设置页打开的账号表单。按目标区分，同一个表单重复打开不换身份。
struct AccountFormRequest: Identifiable {
  let mode: AccountSignInView.Mode

  var id: String {
    switch mode {
    case .add: "add"
    case .relogin(let account): "relogin-\(account.id.uuidString)"
    }
  }
}
