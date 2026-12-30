import SwiftUI

struct LoginView: View {
  private enum Field: Hashable {
    case serverURL, submit
  }

  @StateObject private var viewModel: LoginViewModel
  @State private var showsScanLoginNotice = false
  /// 键盘或说明收起后要去的地方。系统会把焦点还给打开它们的控件，要等完全收完再移。
  @State private var pendingFocus: Field?
  @FocusState private var focusedField: Field?

  init(manager: SessionManager) {
    _viewModel = StateObject(wrappedValue: LoginViewModel(manager: manager))
  }
  @EnvironmentObject private var notificationManager: NotificationManager

  var body: some View {
    HStack {
      VStack(spacing: 40) {
        Image("SettingsLogoGlass")
          .resizable()
          .scaledToFit()
          .frame(width: 500, height: 300)

        Text("MoviePilot")
          .font(.title)
          .bold()

        VStack(spacing: 20) {
          TextField("服务器地址 (例如 http://192.168.1.5:3000)", text: $viewModel.serverURL)
            .keyboardType(.URL)
            .focused($focusedField, equals: .serverURL)

          TextField("用户名", text: $viewModel.username)
            .textContentType(.username)

          SecureField("密码", text: $viewModel.password)
            .textContentType(.password)

          if viewModel.showsMFAUnsupportedNotice {
            Text("当前账号已开启 MFA，TV 端暂不支持，请关闭 MFA 后重试")
              .font(.callout)
              .foregroundStyle(.red)
          } else if viewModel.showsUnsavedSessionNotice {
            Text("上次未保存登录信息，请重新登录。")
              .font(.callout)
              .foregroundStyle(.secondary)
          }

          Button(action: {
            // 登录中保持可聚焦：tvOS 上聚焦元素变 disabled 会导致焦点跳走；
            // 点击在加载中被忽略，防重入由 guard 完成。
            guard !viewModel.isLoading else { return }
            Task {
              await viewModel.login()
            }
          }) {
            HStack(spacing: 8) {
              // 图标位常驻，加载时转圈就地替换图标，文字不左右挪。
              LoadingIcon(systemImage: AppSymbol.account, isLoading: viewModel.isLoading)
              Text(viewModel.isLoading ? "登录中" : "登录")
            }
            .frame(maxWidth: .infinity)
          }
          .disabled(!canSubmit)
          .focused($focusedField, equals: .submit)

          Button {
            guard !viewModel.isLoading else { return }
            showsScanLoginNotice = true
          } label: {
            Label("扫码登录", systemImage: AppSymbol.scanLogin)
              .frame(maxWidth: .infinity)
          }
          .disabled(viewModel.isLoading)
        }
        .frame(width: 600)
      }
    }
    // 键盘用「下一项」连着填，收起后焦点会回到最先点开的输入框。填齐了就直接去登录。
    .onSubmit { if canSubmit { pendingFocus = .submit } }
    // 说明关掉后回到服务器地址，不用再从最底下往上按。
    .onChange(of: showsScanLoginNotice) { _, isShowing in
      pendingFocus = isShowing ? nil : .serverURL
    }
    .deferredFocus($pendingFocus, focused: $focusedField) { target in
      !viewModel.isLoading && (target != .submit || canSubmit)
    }
    // MoviePilot 的登录令牌默认 8 天过期，服务重启也会作废，且没有续期接口，扫码换来的登录留不住，所以只给说明。
    .alert("扫码登录还没做 🥲", isPresented: $showsScanLoginNotice) {
      // 取消角色让返回键也能关掉说明。
      Button("好，用密码", role: .cancel) {}
    } message: {
      Text(
        """
        MoviePilot 规定登录 8 天过期，它一重启也得重扫。
        用密码只需登录一次，TV 端会安全保存账号密码，自动重新登录。
        """)
    }
    .onChange(of: viewModel.errorMessage) { _, newValue in
      if let message = newValue {
        notificationManager.show(message: message, type: .error)
        viewModel.errorMessage = nil
      }
    }
  }

  private var canSubmit: Bool {
    !viewModel.serverURL.isEmpty && !viewModel.username.isEmpty && !viewModel.password.isEmpty
  }
}
