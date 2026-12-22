import SwiftUI

/// 多账号界面需要的账号簿：列表、当前账号和切换、添加、退出、移除。
///
/// 账号簿由可观察对象实现，界面随列表变化刷新。
/// 环境里没有账号簿时（`\.accountBook` 为空），设置页和根视图保持单账号的样子。
@MainActor
protocol AccountBook: AnyObject, Observable {
  /// 按添加顺序排列，切换后不调整位置。
  var accounts: [AccountSummary] { get }
  /// 当前使用的账号；退出登录、移除当前账号或需要重新登录时为空。
  var currentAccountID: AccountSummary.ID? { get }
  /// 上次使用的账号，选择账号页的默认焦点和「添加账号」预填的服务器都按它来。
  var lastUsedAccountID: AccountSummary.ID? { get }
  /// 正在进入的账号：切换或冷启动准备期间，过渡画面显示它；为空时显示当前账号。
  var activatingAccountID: AccountSummary.ID? { get }
  /// 「启动时选择账号」开关。
  var selectsAccountAtLaunch: Bool { get set }
  /// 冷启动正在等待选择账号。只有匹配上次可恢复账号的主屏卡片才能跳过选择。
  var awaitsLaunchSelection: Bool { get }

  /// 尝试恢复已保存的登录信息。需要重新登录时返回目标账号供界面填写表单。
  func switchAccount(to id: AccountSummary.ID) -> AccountSummary?
  var signInTarget: AccountSummary? { get }
  func consumeSignInTarget()
  func beganChoosingAccount()
  /// 登录一个账号并切换过去。登录成功前当前账号不受影响；列表里已有同一账号时只更新它的登录信息。
  func addAccount(serverURL: String, username: String, password: String) async throws
  /// 登录名可以更正，服务器和目标用户编号固定。
  func relogin(_ account: AccountSummary, username: String, password: String) async throws
  /// 退出登录：清掉登录信息和搜索记录，账号留在列表里。
  func logout(_ account: AccountSummary)
  /// 从这台 Apple TV 删除账号的登录信息和全部本机数据。
  func remove(_ account: AccountSummary) -> Bool
}

extension AccountBook {
  var currentAccount: AccountSummary? { account(currentAccountID) }
  var lastUsedAccount: AccountSummary? { account(lastUsedAccountID) }
  /// 过渡画面上显示的账号。
  var enteringAccount: AccountSummary? { account(activatingAccountID) ?? currentAccount }

  func account(_ id: AccountSummary.ID?) -> AccountSummary? {
    guard let id else { return nil }
    return accounts.first { $0.id == id }
  }
}

extension EnvironmentValues {
  /// 账号簿由会话机制注入；没注入时多账号界面不出现。
  @Entry var accountBook: (any AccountBook)? = nil
}

/// 列表里一个账号的显示信息。身份由账号簿决定，界面只拿它比较和寻址。
nonisolated struct AccountSummary: Identifiable, Equatable {
  typealias ID = UUID

  enum Credential: Equatable {
    case keychain
    case plaintext
    /// 钥匙串存不进、又没同意明文保存，只在这次运行有效。
    case sessionOnly
    case needsSignIn(SignInReason)
  }

  typealias SignInReason = StoredAccount.SignInReason

  let id: ID
  let loginID: UUID
  let owner: AccountOwner?
  let username: String
  let loginName: String
  /// 规范化后的服务器地址。
  let serverURL: String
  /// 仅引用本机缩略图，内容更新后文件名改变。
  let avatar: URL?
  let isAdministrator: Bool
  let credential: Credential
  /// 上次确认的 MoviePilot 版本，当前账号是这次读到的版本。
  let backendVersion: String?

  var needsSignIn: Bool {
    if case .needsSignIn = credential { return true }
    return false
  }

  /// 列表里显示的地址：去掉协议和末尾的斜杠，保留端口和反代路径。
  var serverDisplayName: String {
    var text = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
    for scheme in ["https://", "http://"] where text.lowercased().hasPrefix(scheme) {
      text.removeFirst(scheme.count)
      break
    }
    while text.hasSuffix("/") { text.removeLast() }
    return text.isEmpty ? serverURL : text
  }

  /// 「管理员 · 192.168.1.5:3000」；普通账号只显示地址。
  var subtitle: String {
    isAdministrator ? "管理员 · \(serverDisplayName)" : serverDisplayName
  }

  var roleText: String { isAdministrator ? "管理员" : "普通用户" }

  var credentialText: String {
    switch credential {
    case .keychain: "钥匙串保存"
    case .plaintext: "明文保存"
    case .sessionOnly: "仅本次登录有效"
    case .needsSignIn: "需要重新登录"
    }
  }

  /// 重新登录页的提示。
  var signInMessage: String {
    switch credential {
    case .needsSignIn(.mfaUnsupported): "当前账号已开启 MFA，TV 端暂不支持，请关闭 MFA 后重试。"
    case .needsSignIn(.signedOut): "请输入密码。"
    case .needsSignIn(.notSaved): "上次未保存登录信息，请重新输入密码。"
    case .needsSignIn(.expired), .keychain, .plaintext, .sessionOnly: "登录已失效，请重新输入密码。"
    }
  }
}

/// 弹框时固定操作和目标账号，确认时由账号簿复核目标身份。
nonisolated enum AccountConfirmation: Equatable {
  case logout(AccountSummary)
  case remove(AccountSummary)

  var title: String {
    switch self {
    case .logout(let account): "退出“\(account.username)”？"
    case .remove(let account): "移除“\(account.username)”？"
    }
  }

  var message: String {
    switch self {
    case .logout(let account):
      return "\(account.serverURL)\n账号会留在列表里，下次使用要重新输入密码。搜索记录会清除，其他设置保留。"
    case .remove(let account):
      return """
        \(account.serverURL)
        将从这台 Apple TV 删除该账号的登录信息、设置、搜索记录和播放记忆，未结束的试看订阅将不再由本机自动清理。
        服务器上的订阅、下载和观看记录不受影响。
        """
    }
  }
}

extension View {
  /// 退出登录和移除账号的系统确认框。`onRemoved` 在移除后调用，用来交还焦点。
  func accountConfirmationAlert(
    _ confirmation: Binding<AccountConfirmation?>,
    book: (any AccountBook)?,
    onRemoved: @escaping (AccountSummary) -> Void = { _ in }
  ) -> some View {
    alert(
      confirmation.wrappedValue?.title ?? "",
      isPresented: Binding(
        get: { confirmation.wrappedValue != nil },
        set: { if !$0 { confirmation.wrappedValue = nil } }),
      presenting: confirmation.wrappedValue
    ) { request in
      switch request {
      case .logout(let account):
        Button("退出登录", role: .destructive) { book?.logout(account) }
        Button("取消", role: .cancel) {}
      case .remove(let account):
        Button("移除", role: .destructive) {
          if book?.remove(account) == true { onRemoved(account) }
        }
        Button("取消", role: .cancel) {}
      }
    } message: { request in
      Text(request.message)
    }
  }
}
