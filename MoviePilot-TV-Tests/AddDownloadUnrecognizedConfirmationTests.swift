import Combine
import Foundation
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

// MARK: - URLProtocol stub（按顺序回放响应，并捕获 /download/add 请求体）

private actor AddDownloadUnrecognizedStub {
  static let shared = AddDownloadUnrecognizedStub()

  private var queuedResponses: [String] = []
  private(set) var settingsResponse = (200, "{}")

  func setSettings(status: Int = 200, version: String? = nil) {
    settingsResponse = (status, version.map { #"{"BACKEND_VERSION":"\#($0)"}"# } ?? "{}")
  }
  private var capturedBodies: [Data] = []
  private var heldRequest: Int?
  private var heldResponse: CheckedContinuation<Void, Never>?

  func reset(responses: [String], holdingRequest: Int? = nil) {
    releaseResponse()
    setSettings()
    heldRequest = holdingRequest
    queuedResponses = responses
    capturedBodies.removeAll()
  }

  func response(for body: Data) async -> String {
    capturedBodies.append(body)
    let response = queuedResponses.isEmpty ? #"{"success":true}"# : queuedResponses.removeFirst()
    if capturedBodies.count == heldRequest {
      await withCheckedContinuation { heldResponse = $0 }
    }
    return response
  }

  func releaseResponse() {
    heldResponse?.resume()
    heldResponse = nil
    heldRequest = nil
  }

  var bodyCount: Int {
    capturedBodies.count
  }

  func bodyText(at index: Int) -> String {
    guard capturedBodies.indices.contains(index) else { return "" }
    return String(data: capturedBodies[index], encoding: .utf8) ?? ""
  }
}

private final class AddDownloadUnrecognizedURLProtocol: URLProtocol {
  /// 回放队列里写这个值表示连接直接失败，用来验证确认后重发的网络错误分支。
  static let networkFailureResponse = "network-error"

  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "add-download-unrecognized.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let box = AddDownloadUnrecognizedURLProtocolClientBox(protocolInstance: self, client: client)
    // 面板显示时还会加载设置，只有添加下载请求参与回放和计数。
    if box.request.httpMethod == "GET" {
      if box.request.url?.path.hasSuffix("/system/global") == true {
        loadingTask = Task {
          let (status, json) = await AddDownloadUnrecognizedStub.shared.settingsResponse
          if status < 0 { box.failWithNetworkError(code: status) }
          else { box.succeed(with: json, status: status) }
        }
        return
      }
      // 面板只额外请求设置和 `/download/paths`；目录列表按空返回。
      box.succeed(with: "[]")
      return
    }
    let body = Self.bodyData(from: box.request)
    loadingTask = Task {
      let responseText = await AddDownloadUnrecognizedStub.shared.response(for: body)
      guard !Task.isCancelled else { return }
      if responseText == Self.networkFailureResponse {
        box.failWithNetworkError()
      } else {
        box.succeed(with: responseText)
      }
    }
  }

  private static func bodyData(from request: URLRequest) -> Data {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class AddDownloadUnrecognizedURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?
  let request: URLRequest

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
    self.request = protocolInstance.request
  }

  func succeed(with responseText: String, status: Int = 200) {
    guard let url = request.url else { return }
    let httpResponse = HTTPURLResponse(
      url: url,
      statusCode: status,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(protocolInstance, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: Data(responseText.utf8))
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func failWithNetworkError(code: Int = NSURLErrorNotConnectedToInternet) {
    client?.urlProtocol(
      protocolInstance,
      didFailWithError: NSError(
        domain: NSURLErrorDomain, code: code))
  }
}

@MainActor
private final class DownloadSheetPresentation: ObservableObject {
  @Published var isPresented = false
  weak var model: AddDownloadViewModel?
}

private struct DownloadSheetHost: View {
  @ObservedObject var presentation: DownloadSheetPresentation
  let apiService: APIService
  let torrent: TorrentInfo

  var body: some View {
    Text("资源卡")
      .sheet(isPresented: $presentation.isPresented) {
        AddDownloadSheet(apiService: apiService) { service in
          let model = AddDownloadViewModel(torrent: torrent, apiService: service)
          presentation.model = model
          return model
        }
      }
  }
}

// MARK: - 测试

@MainActor
final class AddDownloadUnrecognizedConfirmationTests: XCTestCase {
  private static let requiresConfirmationResponse =
    #"{"success":false,"message":"无法识别媒体信息","data":{"download_id":null,"requires_confirmation":true}}"#
  private static let successResponse = #"{"success":true,"data":{"download_id":"hash"}}"#

  override func setUp() async throws {
    XCTAssertTrue(
      APIService.installURLProtocolForTesting(AddDownloadUnrecognizedURLProtocol.self))
    await AddDownloadUnrecognizedStub.shared.reset(responses: [])
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(AddDownloadUnrecognizedURLProtocol.self)
    await AddDownloadUnrecognizedStub.shared.reset(responses: [])
  }

  func testFirstUnrecognizedFailureShowsConfirmationWithoutSendingFlag() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()

    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)
    // 待确认不是错误：不能先报一次「无法识别媒体信息」。
    XCTAssertNil(viewModel.errorMessage)
    let body = try await Self.topLevelBody(at: 0)
    XCTAssertNil(body["allow_unrecognized"])
    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 1)
  }

  func testPrefilledTorrentIdentityIsRecheckedBeforeSubmitting() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [Self.successResponse])
    let api = makeService()
    var torrent = Self.torrentFixture()
    torrent.media_source = "douban"
    torrent.media_id = "603"
    let model = AddDownloadViewModel(torrent: torrent, apiService: api)
    XCTAssertEqual(model.mediaId, "603")
    await AddDownloadUnrecognizedStub.shared.setSettings(version: "v2.15.6")
    _ = try await api.fetchSettings()
    await model.addDownload()
    let sent = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(sent, 0)
    XCTAssertEqual(model.errorMessage, BackendChanged.server.localizedDescription)
  }

  func testIgnoredMusicSourceDoesNotRequireV3WhenSubmittingVideo() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [Self.successResponse])
    let api = makeService()
    var torrent = Self.torrentFixture()
    torrent.category = "电影"
    torrent.media_source = "theaudiodb"
    torrent.media_id = "123"
    let model = AddDownloadViewModel(torrent: torrent, apiService: api)
    await AddDownloadUnrecognizedStub.shared.setSettings(version: "v2.15.6")
    _ = try await api.fetchSettings()
    await model.addDownload()
    let sent = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(sent, 1)
    XCTAssertNil(model.errorMessage)
    let body = try await Self.topLevelBody(at: 0)
    XCTAssertNil(body["music_type"])
    XCTAssertNil(body["media_id"])
    XCTAssertNil((body["torrent_in"] as? [String: Any])?["media_id"])
  }

  func testConfirmResendsSamePayloadWithAllowUnrecognized() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    var successCount = 0
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(),
      onSuccess: { successCount += 1 },
      apiService: makeService()
    )
    // 用非默认设置提交，才能证明重发沿用被拒的那份请求体，而不是重新读界面。
    viewModel.selectedDownloader = "clientA"
    viewModel.selectedDirectory = "/library/a"
    viewModel.mediaId = "603"

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 确认期间设置被改动，也只能按首次提交的内容重发。
    viewModel.selectedDownloader = "clientB"
    viewModel.selectedDirectory = "/library/b"
    viewModel.mediaId = "999"

    await viewModel.confirmUnrecognizedDownload()?.value

    XCTAssertEqual(successCount, 1)
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertNil(viewModel.errorMessage)

    let first = try await Self.topLevelBody(at: 0)
    var second = try await Self.topLevelBody(at: 1)
    XCTAssertEqual(second["downloader"] as? String, "clientA")
    XCTAssertEqual(second["save_path"] as? String, "/library/a")
    XCTAssertEqual(second["media_id"] as? String, "603")
    XCTAssertNil(first["allow_unrecognized"])
    XCTAssertEqual(second["allow_unrecognized"] as? Bool, true)
    // 除确认标记外，重发的请求体必须和确认时那次完全一致。
    second.removeValue(forKey: "allow_unrecognized")
    XCTAssertEqual(second as NSDictionary, first as NSDictionary)
  }

  func testCancelSendsNothingAndNextSubmitReidentifies() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    viewModel.cancelUnrecognizedDownload()
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertNil(viewModel.errorMessage)
    let countAfterCancel = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(countAfterCancel, 1)

    // 取消后再按「下载」按当前设置重新识别，不带确认标记。
    await viewModel.addDownload()
    let body = try await Self.topLevelBody(at: 1)
    XCTAssertNil(body["allow_unrecognized"])
  }

  func testMenuDismissalDropsPendingConfirmation() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 按 Menu 关闭弹窗：系统只把 isPresented 置 false，由 onChange 补一次清理。
    viewModel.isShowingUnrecognizedConfirmation = false
    viewModel.dismissedUnrecognizedConfirmation()
    // 清理真的生效：没有待确认请求时确认方法什么都不启动。
    XCTAssertNil(viewModel.confirmUnrecognizedDownload())

    await viewModel.addDownload()
    let body = try await Self.topLevelBody(at: 1)
    XCTAssertNil(body["allow_unrecognized"])
  }

  func testDismissalAfterConfirmDoesNotSwallowTheResend() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 点「继续下载」后弹窗关闭会触发 onChange 清理：它不能把已经取走的请求再清掉。
    let confirmation = viewModel.confirmUnrecognizedDownload()
    viewModel.dismissedUnrecognizedConfirmation()
    await confirmation?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 2)
    let body = try await Self.topLevelBody(at: 1)
    XCTAssertEqual(body["allow_unrecognized"] as? Bool, true)
  }

  func testOrdinaryFailureStillShowsBackendMessage() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      #"{"success":false,"message":"任务添加失败"}"#
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()

    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertEqual(viewModel.errorMessage, "任务添加失败")
  }

  func testMalformedConfirmationPayloadIsTreatedAsOrdinaryFailure() async throws {
    // 形状不对的 data 不能弹出确认：只按原错误处理，失败关闭。
    for response in [
      #"{"success":false,"message":"无法识别媒体信息","data":{"requires_confirmation":"true"}}"#,
      #"{"success":false,"message":"无法识别媒体信息","data":"oops"}"#,
      #"{"success":false,"message":"无法识别媒体信息","data":[]}"#,
    ] {
      await AddDownloadUnrecognizedStub.shared.reset(responses: [response])
      let viewModel = AddDownloadViewModel(
        torrent: Self.torrentFixture(), apiService: makeService())

      await viewModel.addDownload()

      XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation, response)
      XCTAssertEqual(viewModel.errorMessage, "无法识别媒体信息", response)
    }
  }

  func testInvalidDownloadReceiptDoesNotOfferConfirmationOrRetry() async throws {
    for response in [
      "{", "{}",
      #"{"message":"无法识别媒体信息","data":{"requires_confirmation":true}}"#,
      #"{"success":null,"message":"无法识别媒体信息","data":{"requires_confirmation":true}}"#,
    ] {
      await AddDownloadUnrecognizedStub.shared.reset(responses: [response])
      let viewModel = AddDownloadViewModel(torrent: Self.torrentFixture(), apiService: makeService())
      await viewModel.addDownload()
      XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation, response)
      XCTAssertEqual(viewModel.errorMessage, APIError.unconfirmedWriteText, response)
      let count = await AddDownloadUnrecognizedStub.shared.bodyCount
      XCTAssertEqual(count, 1)
    }
  }

  func testConfirmationFlagOnConfirmedRetryFallsBackToError() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.requiresConfirmationResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()
    await viewModel.confirmUnrecognizedDownload()?.value

    // 已经带 allow_unrecognized 重发仍被要求确认：按失败处理，不能再次弹窗。
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertEqual(viewModel.errorMessage, "无法识别媒体信息")
  }

  func testNetworkFailureOnConfirmedRetryShowsError() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse,
      AddDownloadUnrecognizedURLProtocol.networkFailureResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: makeService())

    await viewModel.addDownload()
    await viewModel.confirmUnrecognizedDownload()?.value

    // 网络错误不能静默：弹窗已按用户确认关闭，错误要写在面板提示行里。
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertEqual(viewModel.errorMessage, "网络连接不可用，这次操作没有执行，请检查网络")
    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 2)
  }

  func testConfirmationIsNotReplayedAfterAccountChange() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let service = makeService()
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: service)

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 面板还开着时换账号：旧的待确认请求不能落到新账号上。
    service.replaceSessionForTesting(
      baseURL: "http://add-download-unrecognized.local",
      token: "account-b-token",
      currentUser: Self.token(
        userId: 7, accessToken: "account-b-token", userName: "account-b")
    )
    await viewModel.confirmUnrecognizedDownload()?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 1)
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertEqual(viewModel.errorMessage, AddDownloadViewModel.sessionChangedMessage)
  }

  func testAccountSwitchBetweenConfirmAndTaskIsNotSent() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let service = makeService()
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: service)

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 点「继续下载」只同步取走请求并排入任务；在任务真正发请求前切到另一个账号。
    let confirmation = viewModel.confirmUnrecognizedDownload()
    service.replaceSessionForTesting(
      baseURL: "http://add-download-unrecognized.local",
      token: "account-b-token",
      currentUser: Self.token(
        userId: 7, accessToken: "account-b-token", userName: "account-b")
    )
    await confirmation?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 1)
    XCTAssertEqual(viewModel.errorMessage, AddDownloadViewModel.sessionChangedMessage)
  }

  func testConfirmationRechecksSupportAfterTheServerVersionChanges() async throws {
    for next in ["v2.15.6", nil, "bad", "v3.3.5"] as [String?] {
      await AddDownloadUnrecognizedStub.shared.reset(responses: [
        Self.requiresConfirmationResponse, Self.successResponse,
      ])
      let api = makeService()
      api.authenticationRetryDelaysForTesting = []
      let model = AddDownloadViewModel(torrent: Self.torrentFixture(), apiService: api)
      await model.addDownload()
      XCTAssertTrue(model.isShowingUnrecognizedConfirmation)
      await AddDownloadUnrecognizedStub.shared.setSettings(version: next)
      _ = try await api.fetchSettings()
      await model.confirmUnrecognizedDownload()?.value
      let calls = await AddDownloadUnrecognizedStub.shared.bodyCount
      if next == "v3.3.5" {
        XCTAssertEqual(calls, 2)
        XCTAssertNil(model.errorMessage)
        let body = try await Self.topLevelBody(at: 1)
        XCTAssertEqual(body["allow_unrecognized"] as? Bool, true)
      } else {
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(model.errorMessage?.contains(next == "v2.15.6" ? "服务器已更新" : "没有执行") == true)
        await AddDownloadUnrecognizedStub.shared.setSettings(version: "v3.3.5")
        await api.verifyAccount()
        XCTAssertNil(model.confirmUnrecognizedDownload())
        let finalCalls = await AddDownloadUnrecognizedStub.shared.bodyCount
        XCTAssertEqual(finalCalls, 1)
      }
    }
  }

  func testConfirmationDoesNotSendOrReplayWhenVersionCheckFails() async throws {
    let stub = AddDownloadUnrecognizedStub.shared
    for (status, reason) in [
      (NSURLErrorNotConnectedToInternet, "网络连接不可用"), (NSURLErrorTimedOut, "服务器暂时没有响应"),
      (503, "服务器暂时不可用"), (429, "请求过于频繁"),
    ] {
      await stub.reset(responses: [Self.requiresConfirmationResponse, Self.successResponse])
      let api = makeService()
      api.authenticationRetryDelaysForTesting = []
      let model = AddDownloadViewModel(torrent: Self.torrentFixture(), apiService: api)
      await model.addDownload()
      XCTAssertTrue(model.isShowingUnrecognizedConfirmation)
      await stub.setSettings(status: status)
      _ = try? await api.fetchSettings()
      XCTAssertEqual(api.backendVersion, BackendVersion("v3.2.12").afterRefreshFailure)
      await model.confirmUnrecognizedDownload()?.value
      XCTAssertTrue(model.errorMessage?.contains(reason + "，这次操作没有执行") == true, "\(model.errorMessage ?? "")")
      await stub.setSettings(version: "v3.3.5")
      await api.verifyAccount()
      XCTAssertNil(model.confirmUnrecognizedDownload())
      let calls = await stub.bodyCount
      XCTAssertEqual(calls, 1)
    }
  }

  func testSameInstanceRenewalKeepsDownloadConfirmation() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let service = makeService()
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: service)

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // 确认框绑定这次下载的目标和会话实例。同账号换票仍可确认，切到别人再切回来则不能沿用。
    service.replaceSessionForTesting(
      baseURL: "http://add-download-unrecognized.local",
      token: "refreshed-token",
      currentUser: Self.token(
        userId: 602, accessToken: "refreshed-token", userName: "add-download-user")
    )
    await viewModel.confirmUnrecognizedDownload()?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 2)
    XCTAssertFalse(viewModel.isShowingUnrecognizedConfirmation)
    XCTAssertNil(viewModel.errorMessage)
  }

  func testConfirmationIsNotReplayedAfterSwitchingAccountAndBack() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let service = makeService()
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(), apiService: service)

    await viewModel.addDownload()
    XCTAssertTrue(viewModel.isShowingUnrecognizedConfirmation)

    // A→B→A：身份字符串会重新相等，但会话作用域已经换过，旧请求不能重发。
    service.replaceSessionForTesting(
      baseURL: "http://add-download-unrecognized.local",
      token: "account-b-token",
      currentUser: Self.token(
        userId: 7, accessToken: "account-b-token", userName: "account-b")
    )
    service.replaceSessionForTesting(
      baseURL: "http://add-download-unrecognized.local",
      token: "add-download-token",
      currentUser: Self.token(
        userId: 602, accessToken: "add-download-token", userName: "add-download-user")
    )
    await viewModel.confirmUnrecognizedDownload()?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 1)
    XCTAssertEqual(viewModel.errorMessage, AddDownloadViewModel.sessionChangedMessage)
  }

  func testUnrecognizedConfirmationIsGatedByBackendVersion() async throws {
    // 新行为版本限制：官方起始版本 v3.0.0 起才弹确认；
    // v2.15.6、版本缺失、解析不了都按原错误处理，不提示也不重发。
    let cases: [(version: String?, expectsConfirmation: Bool)] = [
      ("v3.0.0", true),
      ("v3.0.3", true),
      ("v3.0.10-1", true),
      ("v3.3.4", true),
      ("v2.15.6", false),
      (nil, false),
      ("beta", false),
    ]

    for testCase in cases {
      await AddDownloadUnrecognizedStub.shared.reset(responses: [
        Self.requiresConfirmationResponse
      ])
      let viewModel = AddDownloadViewModel(
        torrent: Self.torrentFixture(), apiService: makeService(backendVersion: testCase.version))

      await viewModel.addDownload()

      let label = testCase.version ?? "nil"
      XCTAssertEqual(
        viewModel.isShowingUnrecognizedConfirmation, testCase.expectsConfirmation, label)
      if testCase.expectsConfirmation {
        XCTAssertNil(viewModel.errorMessage, label)
      } else {
        // 不走新行为时不能静默：后端文案照旧显示。
        XCTAssertEqual(viewModel.errorMessage, "无法识别媒体信息", label)
      }
      let body = try await Self.topLevelBody(at: 0)
      XCTAssertNil(body["allow_unrecognized"], label)
    }
  }

  func testMinimumBackendVersionStillResendsConfirmedDownload() async throws {
    await AddDownloadUnrecognizedStub.shared.reset(responses: [
      Self.requiresConfirmationResponse, Self.successResponse,
    ])
    let viewModel = AddDownloadViewModel(
      torrent: Self.torrentFixture(),
      apiService: makeService(backendVersion: "v3.0.0")
    )

    await viewModel.addDownload()
    await viewModel.confirmUnrecognizedDownload()?.value

    let count = await AddDownloadUnrecognizedStub.shared.bodyCount
    XCTAssertEqual(count, 2)
    let body = try await Self.topLevelBody(at: 1)
    XCTAssertEqual(body["allow_unrecognized"] as? Bool, true)
  }

  func testAutomaticTypePrefillKeepsEditableTextFieldWhenCleared() async throws {
    var torrent = Self.torrentFixture()
    torrent.media_source = "douban"
    torrent.media_id = "123"
    let client = makeService()
    let presentation = DownloadSheetPresentation()
    let host = UIHostingController(rootView: DownloadSheetHost(
      presentation: presentation, apiService: client, torrent: torrent).environmentObject(client))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func textField(in view: UIView) -> UITextField? {
      if let field = view as? UITextField { return field }
      for child in view.subviews {
        if let field = textField(in: child) { return field }
      }
      return nil
    }
    presentation.isPresented = true
    try await waitForSheet {
      guard let sheet = host.presentedViewController, let model = presentation.model else { return false }
      return sheet.viewIfLoaded?.window != nil && sheet.transitionCoordinator == nil
        && !sheet.isBeingPresented && !model.isLoading && textField(in: sheet.view)?.text == "123"
    }
    let sheet = try XCTUnwrap(host.presentedViewController)
    let field = try XCTUnwrap(textField(in: sheet.view))
    XCTAssertTrue(field.isEnabled)
    XCTAssertTrue(field.isUserInteractionEnabled)
    let model = try XCTUnwrap(presentation.model)
    XCTAssertEqual(model.mediaType, "")
    model.mediaId = ""
    try await waitForSheet { field.text?.isEmpty == true && field.window != nil }
    XCTAssertTrue(textField(in: sheet.view) === field)
    XCTAssertTrue(field.isEnabled)
    presentation.isPresented = false
    try await waitForSheet { host.presentedViewController == nil }
  }

  func testReopenedSheetSurvivesLateDownloadSuccess() async throws {
    try await checkReopenedSheet(requiresConfirmation: false)
  }

  func testReopenedSheetSurvivesLateConfirmedDownloadSuccess() async throws {
    try await checkReopenedSheet(requiresConfirmation: true)
  }

  private func checkReopenedSheet(requiresConfirmation: Bool) async throws {
    let stub = AddDownloadUnrecognizedStub.shared
    let responses = requiresConfirmation
      ? [Self.requiresConfirmationResponse, Self.successResponse] : [Self.successResponse]
    await stub.reset(responses: responses + responses, holdingRequest: responses.count)
    let presentation = DownloadSheetPresentation()
    let client = makeService()
    let host = UIHostingController(rootView: DownloadSheetHost(
      presentation: presentation, apiService: client, torrent: Self.torrentFixture()).environmentObject(client))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    func open() async throws -> AddDownloadViewModel {
      presentation.isPresented = true
      try await waitForSheet {
        guard let sheet = host.presentedViewController, let model = presentation.model else { return false }
        return sheet.viewIfLoaded?.window != nil && sheet.transitionCoordinator == nil
          && !sheet.isBeingPresented && !model.isLoading
      }
      let model = try XCTUnwrap(presentation.model)
      XCTAssertNil(model.loadErrorMessage)
      return model
    }

    func submit(_ model: AddDownloadViewModel) async throws -> Task<Void, Never> {
      if !requiresConfirmation { return Task { await model.addDownload() } }
      await model.addDownload()
      XCTAssertTrue(model.isShowingUnrecognizedConfirmation)
      try await waitForSheet {
        guard let alert = host.presentedViewController?.presentedViewController else { return false }
        return !alert.isBeingPresented && alert.transitionCoordinator == nil
      }
      return try XCTUnwrap(model.confirmUnrecognizedDownload())
    }

    let original = try await open()
    let pending = try await submit(original)
    try await waitForSheet {
      let count = await stub.bodyCount
      return count == responses.count && host.presentedViewController?.presentedViewController == nil
    }
    presentation.isPresented = false
    try await waitForSheet { host.presentedViewController == nil }
    let reopened = try await open()
    XCTAssertFalse(original === reopened)
    reopened.selectedDirectory = "/library/new"
    let controller = try XCTUnwrap(host.presentedViewController)

    // 同一资源的第二次呈现已完成，才让第一次提交成功。
    await stub.releaseResponse()
    await pending.value
    XCTAssertFalse(original.isSubmitting)
    XCTAssertNil(original.errorMessage)
    XCTAssertNil(original.onSuccess)
    XCTAssertTrue(presentation.isPresented)
    XCTAssertTrue(host.presentedViewController === controller)
    XCTAssertFalse(controller.isBeingDismissed)
    XCTAssertEqual(reopened.selectedDirectory, "/library/new")

    // 新面板自身提交成功仍应自动关闭，而且使用新草稿。
    let current = try await submit(reopened)
    await current.value
    try await waitForSheet { !presentation.isPresented && host.presentedViewController == nil }
    let count = await stub.bodyCount
    XCTAssertEqual(count, responses.count * 2)
    let body = try await Self.topLevelBody(at: count - 1)
    XCTAssertEqual(body["save_path"] as? String, "/library/new")
    XCTAssertEqual(body["allow_unrecognized"] as? Bool, requiresConfirmation ? true : nil)
  }

  private func waitForSheet(line: UInt = #line, _ ready: () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while ContinuousClock.now < deadline {
      if await ready() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("等待下载面板状态变化超时", line: line)
    throw CancellationError()
  }

  // MARK: - 夹具

  private func makeService(backendVersion: String? = "v3.2.12") -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "http://add-download-unrecognized.local"
    service.tokenForTesting = "add-download-token"
    service.currentUserForTesting = Token(
      access_token: "add-download-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 602,
      user_name: "add-download-user",
      avatar: nil
    )
    if let backendVersion {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    }
    return service
  }

  private static func topLevelBody(at index: Int) async throws -> [String: Any] {
    let text = await AddDownloadUnrecognizedStub.shared.bodyText(at: index)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
  }

  private static func torrentFixture() -> TorrentInfo {
    TorrentInfo(
      site: 1,
      site_name: "站点",
      site_order: nil,
      title: "测试资源",
      description: nil,
      enclosure: "https://example.com/test.torrent",
      page_url: nil,
      size: 1024,
      seeders: nil,
      peers: nil,
      pubdate: nil,
      uploadvolumefactor: 1,
      downloadvolumefactor: 1,
      pri_order: nil,
      labels: nil,
      volume_factor: nil
    )
  }

  private static func token(userId: Int, accessToken: String, userName: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: userId,
      user_name: userName,
      avatar: nil
    )
  }
}
