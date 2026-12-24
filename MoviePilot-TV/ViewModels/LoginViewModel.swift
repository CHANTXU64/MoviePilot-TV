import Foundation
import SwiftUI
import Combine

@MainActor
class LoginViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var serverURL: String = ""
  @Published var username: String = ""
  @Published var password: String = ""
  @Published private(set) var showsMFAUnsupportedNotice = false
  @Published private(set) var showsUnsavedSessionNotice = false
  @Published var isLoading = false
  @Published var errorMessage: String?

  private let manager: SessionManager

  init(manager: SessionManager) {
    self.manager = manager
    if let draft = manager.loginDraft {
      serverURL = draft.serverURL
      username = draft.username
      password = draft.password ?? ""
      showsMFAUnsupportedNotice = draft.reason == .mfaUnsupported
      showsUnsavedSessionNotice = draft.reason == .sessionNotSaved
    } else {
      serverURL = manager.session.baseURL
    }

    #if DEBUG
    // UI 预览：场景可在登录草稿之外再请求自动提交一次，用于展示「提交中 / 登录失败」。
    // 延迟到首帧渲染后再发请求，确保 LoginView 的 errorMessage onChange 已经挂上。
    if UIPreviewMode.isEnabled(),
      UIPreviewBackend.shared.context(UIPreviewContextKey.loginAutoSubmit) == "1"
    {
      Task { [weak self] in
        try? await Task.sleep(for: .seconds(0.4))
        guard let self else { return }
        _ = await self.login()
      }
    }
    #endif
  }

  func login() async -> Bool {
    guard !isLoading else { return false }
    isLoading = true
    showsUnsavedSessionNotice = false
    errorMessage = nil
    defer { isLoading = false }
    manager.updateLoginDraft(
      serverURL: serverURL,
      username: username,
      password: password
    )

    do {
      _ = try await manager.login(
        username: username,
        password: password,
        serverURL: serverURL,
        fromLoginPage: true
      )
      showsMFAUnsupportedNotice = false
      return true
    } catch APIError.mfaUnsupported {
      manager.updateLoginDraft(
        serverURL: serverURL,
        username: username,
        password: password,
        reason: .mfaUnsupported
      )
      showsMFAUnsupportedNotice = true
      errorMessage = LoginFailureMessage.text(for: APIError.mfaUnsupported)
      return false
    } catch APIError.credentialsRejected {
      manager.updateLoginDraft(
        serverURL: serverURL,
        username: username,
        password: password,
        reason: .credentialsRejected
      )
      showsMFAUnsupportedNotice = false
      errorMessage = LoginFailureMessage.text(for: APIError.credentialsRejected)
      return false
    } catch {
      errorMessage = LoginFailureMessage.text(for: error)
      return false
    }
  }
}

/// 登录失败时给用户看的原因，登录页和多账号的登录表单共用。
enum LoginFailureMessage {
  static func text(for error: Error) -> String {
    switch error as? APIError {
    case .invalidURL?:
      return "请填写以 http:// 或 https:// 开头的 MoviePilot 服务器根地址。可包含反向代理路径，请去掉查询参数和 # 片段。"
    case .mfaUnsupported?:
      return "当前账号已开启 MFA，TV 端暂不支持，请关闭 MFA 后重试"
    case .credentialsRejected?:
      return "用户名或密码错误"
    default:
      return "登录失败: \(error.localizedDescription)"
    }
  }
}
