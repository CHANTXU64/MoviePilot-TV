import UIKit
import XCTest

@testable import MoviePilot_TV

/// 多账号界面上的显示文字和头像解析。
final class AccountPresentationTests: XCTestCase {
  private func account(
    _ serverURL: String = "http://192.168.1.5:3000",
    username: String = "kids",
    isAdministrator: Bool = false,
    credential: AccountSummary.Credential = .keychain
  ) -> AccountSummary {
    AccountSummary(
      id: UUID(), loginID: UUID(), owner: nil,
      username: username, loginName: username,
      serverURL: serverURL,
      avatar: nil,
      isAdministrator: isAdministrator,
      credential: credential,
      backendVersion: "v3.3.5")
  }

  func testServerDisplayNameDropsSchemeAndTrailingSlashButKeepsPortAndPath() {
    XCTAssertEqual(account("http://192.168.1.5:3000/").serverDisplayName, "192.168.1.5:3000")
    XCTAssertEqual(account("https://mp.example.com/mp/").serverDisplayName, "mp.example.com/mp")
    XCTAssertEqual(account("HTTP://Nas.local:80").serverDisplayName, "Nas.local:80")
  }

  func testSubtitleNamesAdministratorOnly() {
    XCTAssertEqual(account(isAdministrator: true).subtitle, "管理员 · 192.168.1.5:3000")
    XCTAssertEqual(account().subtitle, "192.168.1.5:3000")
  }

  func testSignInMessageFollowsReason() {
    XCTAssertEqual(account(credential: .needsSignIn(.expired)).signInMessage, "登录已失效，请重新输入密码。")
    XCTAssertEqual(account(credential: .needsSignIn(.signedOut)).signInMessage, "请输入密码。")
    XCTAssertEqual(
      account(credential: .needsSignIn(.notSaved)).signInMessage, "上次未保存登录信息，请重新输入密码。")
    XCTAssertTrue(account(credential: .needsSignIn(.mfaUnsupported)).signInMessage.contains("MFA"))
    XCTAssertTrue(account(credential: .needsSignIn(.expired)).needsSignIn)
    XCTAssertFalse(account(credential: .sessionOnly).needsSignIn)
  }

  func testConfirmationIdentifiesServerAndWarnsAboutLocalTrialCleanup() {
    let kids = account("https://server.local/mp")
    let removal = AccountConfirmation.remove(kids)
    XCTAssertTrue(removal.message.contains(kids.serverURL))
    XCTAssertTrue(removal.message.contains("试看"))
    XCTAssertTrue(removal.message.contains("服务器上的订阅、下载和观看记录不受影响"))
    XCTAssertEqual(removal.title, "移除“kids”？")
    XCTAssertTrue(AccountConfirmation.logout(kids).message.contains(kids.serverURL))
  }

  @MainActor
  func testEmbeddedAvatarAcceptsOnlyBase64ImageDataURL() throws {
    let png = try XCTUnwrap(
      UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
        UIColor.red.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
      }.pngData())
    let dataURL = "data:image/png;base64," + png.base64EncodedString()

    XCTAssertEqual(AccountAvatar.embeddedImageData(dataURL), png)
    XCTAssertEqual(AccountAvatar.embeddedImageData("  DATA:IMAGE/PNG;BASE64," + png.base64EncodedString()), png)
    XCTAssertNil(AccountAvatar.embeddedImageData("data:image/svg+xml;utf8,<svg/>"))
    XCTAssertNil(AccountAvatar.embeddedImageData("https://example.com/a.png"))
    XCTAssertNil(AccountAvatar.embeddedImageData(nil))
  }

  func testFallbackAvatarIsStableForTheSameAccount() {
    let id = UUID()
    let index = AccountAvatar.colorIndex(for: id)
    XCTAssertEqual(AccountAvatar.colorIndex(for: id), index)
    XCTAssertEqual(AccountAvatar.initial(of: "kids"), "K")
    XCTAssertEqual(AccountAvatar.initial(of: "张三"), "张")
    XCTAssertEqual(AccountAvatar.initial(of: "  "), "?")
  }
}
