import Foundation

nonisolated enum APIError: Error {
  case invalidURL
  case networkError(Error)
  case decodingError(Error)
  case invalidResponse(String)
  /// 发送前的本地检查未通过。
  case requestRejected(String)
  /// MoviePilot 返回的业务失败，文案中的数字不代表 HTTP 状态。
  case serverMessage(String)
  case httpStatus(statusCode: Int, message: String?, retryAfter: Date? = nil)
  /// 跳转越过配置边界，或会改变用户确认的操作。
  case untrustedRedirect(RedirectFailure)
  case authenticationChallenge(statusCode: Int, message: String?)
  /// 业务拒绝。由后端版本约定或当前用户探测确认，不能据此判定会话失效。
  case confirmedForbidden(statusCode: Int, message: String?)
  case credentialsRejected
  case mfaUnsupported
  /// 本机没有保存可登录的用户名或密码，请求还没发出就失败。
  case credentialsUnavailable
  case unauthorized
  /// 本轮尚未确认后端版本，只有历史版本也无法确定本次写入的协议、范围或副作用。
  case backendVersionUnavailable
  /// 原写入因认证被拒，没有进入业务处理。登录已经自动恢复，写入不重发。
  case writeNotSent
  case unknown
}

extension APIError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .invalidURL:
      return "无效的请求地址"
    case .networkError(let error):
      return error.localizedDescription
    case .decodingError:
      return "响应解析失败"
    case .invalidResponse(let message), .requestRejected(let message), .serverMessage(let message):
      return message
    case .httpStatus(let code, let message, _):
      return trimmedNonEmpty([message]) ?? "HTTP \(code)"
    case .untrustedRedirect(let failure):
      return failure.message
    case .authenticationChallenge(let statusCode, let message),
      .confirmedForbidden(let statusCode, let message):
      return trimmedNonEmpty([message]) ?? "HTTP \(statusCode)"
    case .credentialsRejected:
      return "用户名或密码错误"
    case .mfaUnsupported:
      return "当前账号已开启 MFA，TV 端暂不支持"
    case .credentialsUnavailable:
      return "未找到保存的凭据"
    case .unauthorized:
      return "登录已失效"
    case .backendVersionUnavailable:
      return "无法确认 MoviePilot 版本，这次操作没有执行。请检查服务器版本和网络连接。"
    case .writeNotSent:
      return "登录已自动恢复，这次操作没有执行，请再操作一次"
    case .unknown:
      return "未知错误"
    }
  }
}

extension APIError {
  enum TemporaryFailure {
    case timeout, offline, server, throttled
  }

  var temporaryFailure: TemporaryFailure? {
    switch self {
    case .httpStatus(408, _, _): return .timeout
    case .httpStatus(429, _, _): return .throttled
    case .httpStatus(500...599, _, _): return .server
    case .networkError(let cause):
      let error = cause as NSError
      guard error.domain == NSURLErrorDomain else { return nil }
      switch URLError.Code(rawValue: error.code) {
      case .timedOut: return .timeout
      case .notConnectedToInternet, .networkConnectionLost: return .offline
      case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return .server
      default: return nil
      }
    default: return nil
    }
  }

  var isTemporary: Bool { temporaryFailure != nil }

  /// 连接还没建立，请求没有到达服务器。连接中断和超时都可能发生在服务器收到请求之后。
  static func failedBeforeSending(_ cause: Error) -> Bool {
    let error = cause as NSError
    guard error.domain == NSURLErrorDomain else { return false }
    switch URLError.Code(rawValue: error.code) {
    case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return true
    default: return false
    }
  }

  /// 详情和剧集组沿用更宽的读取重试范围。认证恢复和写入补核只按临时失败分类判断。
  var canRetryRead: Bool {
    if case .networkError(let cause) = self {
      return !(cause is CancellationError) && (cause as? URLError)?.code != .cancelled
    }
    return isTemporary
  }

  var isNotFound: Bool {
    if case .httpStatus(404, _, _) = self { return true }
    return false
  }

  /// 业务层会据此停止轮询、清空列表或清理资源，结论只对返回它的端点成立。
  var isEndpointRejection: Bool {
    if case .confirmedForbidden = self { return true }
    return isNotFound
  }

  var retryAfter: Date? {
    guard case .httpStatus(429, _, let date) = self else { return nil }
    return date
  }

  /// 只描述失败的这一步。读取、补核或认证恢复的失败不能代替原写入的回执。
  enum WriteFailure: Equatable, Sendable {
    case notSent
    case rejected
    /// 收到业务失败回执。后端可能已经完成部分操作。
    case businessFailure
    case unknown

    init(_ error: Error) {
      switch error {
      // 认证恢复失败只发生在发送前，或原写入被认证拒绝之后，业务都没有处理这次写入。
      case is VerificationFailure, is OwnershipUnconfirmed, is BackendChanged, is EncodingError,
        is AuthenticationRecoveryFailure, APIError.requestRejected, APIError.invalidURL,
        APIError.credentialsUnavailable, APIError.backendVersionUnavailable, APIError.writeNotSent:
        self = .notSent
      case APIError.networkError(let cause) where APIError.failedBeforeSending(cause):
        self = .notSent
      case APIError.httpStatus(let status, _, _):
        // 408 和 5xx 可能出现在提交之后。429 是限流拒绝，不能自动重发写入。
        self = (400...499).contains(status) && status != 408 ? .rejected : .unknown
      case APIError.authenticationChallenge, APIError.confirmedForbidden, APIError.unauthorized,
        APIError.credentialsRejected, APIError.mfaUnsupported:
        self = .rejected
      case APIError.serverMessage:
        self = .businessFailure
      default:
        self = .unknown
      }
    }
  }
}

/// 将认证恢复的失败与原接口的回执分开。开流时搜索层也据此停止降级重搜。
nonisolated struct AuthenticationRecoveryFailure: Error, LocalizedError, Sendable {
  let underlying: Error
  let canRetryRead: Bool

  init(underlying: Error, canRetryRead: Bool = false) {
    self.underlying = underlying
    self.canRetryRead = canRetryRead
  }

  var message: String { underlying.localizedDescription }
  var errorDescription: String? { message }
}

/// MoviePilot 和媒体服务器的跳转错误都保留原始拒绝原因和写入结果。
nonisolated struct RedirectFailure: Equatable, Sendable {
  let reason: RedirectRefusal
  let writeUnconfirmed: Bool

  var message: String {
    let warning = "操作可能已经生效。请先检查操作结果，避免重复提交。"
    let advice: String
    switch reason {
    case .unsafeReplay:
      return "服务器返回了重定向，" + warning
    case .httpsUpgrade(let address):
      advice = writeUnconfirmed
        ? "服务器要求使用 HTTPS，请退出登录，在登录页将服务器地址改为 \(address)。"
        : "服务器使用 https，请把服务器地址改成 \(address) 后重试"
    case .httpsDowngrade:
      advice = "服务器要求改用不加密的 HTTP 连接，已拒绝。请检查反向代理配置。"
    case .redirectLoop:
      advice = "服务器反复跳转，已停止请求。请检查服务器地址或反向代理配置。"
    case .endpointChanged:
      advice = "服务器要求更改接口或请求参数，已拒绝跳转。请检查服务器地址或反向代理配置。"
    case .postBodyRequired:
      advice = "服务器要求改用 GET，无法保留请求内容。请检查服务器地址或反向代理配置。"
    case .proxyPrefix(let address):
      advice = writeUnconfirmed
        ? "服务器使用了反向代理前缀，请核对服务器地址 \(address)。"
        : "服务器使用了反向代理前缀，请将服务器地址改为 \(address) 后重试。"
    case .nonAPIPath(let location):
      advice = "服务器把这个请求重定向到了别的路径（\(location)），请检查服务器地址是否缺少反向代理前缀"
    case .differentOrigin(let origin) where origin.hasPrefix("http://"):
      advice = "服务器要求跳转到其他 HTTP 地址，已拒绝。请核对服务器地址，优先使用 HTTPS。"
    case .differentOrigin(let origin):
      let action = writeUnconfirmed ? "请核对服务器地址。" : "如果这就是你的服务器地址，请改成它后重试"
      advice = "服务器要求跳转到其他地址（\(origin)），已拒绝。" + action
    case .mediaServerChanged:
      advice = "跳转目标不属于当前媒体服务器，请检查 MoviePilot 中的媒体服务器地址。"
    case .mediaServerPrefixChanged:
      advice = "跳转超出了媒体服务器的反向代理路径，请检查反向代理前缀。"
    case .mediaServerDowngrade:
      advice = "媒体服务器要求改用不加密的 HTTP 连接，已拒绝。请检查媒体服务器的反向代理配置。"
    case .unknown:
      advice = "无法确认服务器的跳转地址，已拒绝跳转。请检查服务器地址或反向代理配置。"
    }
    return writeUnconfirmed ? warning + advice : advice
  }
}

extension APIError {
  /// 配置问题由用户处理，不能按临时网络故障反复重试。其他错误保留各业务原有的恢复策略。
  var configurationFailure: RedirectRefusal? {
    guard case .untrustedRedirect(let failure) = self else { return nil }
    return failure.reason
  }

  /// 跳转拒绝自带原请求的读写语义。多步操作不能凭错误码推断是哪一步发出了写入。
  var isUnconfirmedWriteRedirect: Bool {
    guard case .untrustedRedirect(let failure) = self else { return false }
    return failure.writeUnconfirmed
  }

  /// 写入失败的提示。只有确定这一步没有执行时才说“没有执行”，发出后结果不明的提示先去核对。
  static func failureText(_ error: Error?, fallback: String, prefix: String = "") -> String {
    if let text = sharedFailureText(error) { return prefix + text }
    guard let error else { return fallback }
    if WriteFailure(error) == .unknown { return prefix + unconfirmedWriteText }
    let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
    // 发送前的本地检查自带面向用户的原因，例如订阅已变化，不能换成笼统的“请重试”。
    if case APIError.requestRejected(let message) = cause { return prefix + message }
    guard let reason = (cause as? APIError)?.temporaryFailure else { return fallback }
    return prefix + VerificationFailure(reason: reason, underlying: cause).localizedDescription
  }

  /// 业务提示可以说明下一步操作，地址、凭据及技术详情不进入面板或通知。
  static func safeBusinessMessage(_ message: String?) -> String? {
    guard let reason = trimmedNonEmpty([message]),
      reason.range(of: #"(?i)://|[?&]\S+=|token|cookie|authorization|bearer|pass(word|key)|api[_-]?key|secret|密码|密钥|<html|traceback"#,
        options: .regularExpression) == nil
    else { return nil }
    return reason
  }

  static func subscriptionFailureText(_ error: Error?, fallback: String, forkTitle: String? = nil) -> String {
    guard case APIError.serverMessage(let message)? = error else {
      return failureText(error, fallback: fallback, prefix: forkTitle.map { "复用订阅《\($0)》时，" } ?? "")
    }
    guard let reason = safeBusinessMessage(message) else { return fallback }
    return forkTitle.map { "复用订阅《\($0)》失败。\(reason)" } ?? reason
  }

  /// 只记录错误类别和数值码。底层描述可能包含请求地址、授权信息或服务端正文。
  static func diagnosticCategory(_ error: Error) -> String {
    switch error {
    case let verification as VerificationFailure:
      return "VerificationFailure / " + diagnosticCategory(verification.underlying)
    case let recovery as AuthenticationRecoveryFailure:
      return "AuthenticationRecoveryFailure / " + diagnosticCategory(recovery.underlying)
    case APIError.httpStatus(let code, _, _), APIError.confirmedForbidden(let code, _),
      APIError.authenticationChallenge(let code, _):
      return "HTTP \(code)"
    case APIError.networkError(let cause):
      return "network / " + diagnosticCategory(cause)
    case is DecodingError, APIError.decodingError: return "DecodingError"
    case APIError.serverMessage: return "serverMessage"
    case APIError.invalidResponse: return "invalidResponse"
    case APIError.requestRejected: return "requestRejected"
    case let urlError as URLError: return "URLError \(urlError.code.rawValue)"
    case let apiError as APIError: return "APIError / \(WriteFailure(apiError))"
    default: return String(describing: type(of: error))
    }
  }

  /// 读取或核对失败的提示。临时失败按原因说明，其余用调用方的说法。
  static func readFailureText(_ error: Error?, fallback: String, prefix: String = "") -> String {
    guard let text = readFailureReason(error) else { return fallback }
    return prefix + text
  }

  static func readFailureText(_ error: Error) -> String {
    readFailureReason(error) ?? error.localizedDescription
  }

  /// 空列表本身不能说明没查到数据。保留业务拒绝原因，解析失败时说明哪一类数据不可用。
  static func listFailureReason(_ error: Error, content: String) -> String? {
    switch error {
    case APIError.confirmedForbidden(403, let message), APIError.httpStatus(403, let message, _):
      return trimmedNonEmpty([message]) ?? "当前账号没有查看\(content)的权限。"
    case APIError.decodingError, APIError.invalidResponse, is DecodingError:
      return "无法解析服务器返回的\(content)。"
    case APIError.serverMessage(let message):
      return trimmedNonEmpty([message])
    default:
      return readFailureReason(error)
    }
  }

  /// 列表和多步加载可以在原因之外保留「仍显示旧数据」等页面说明。
  static func readFailureReason(_ error: Error?, retry: String = "请稍后再试") -> String? {
    // 核对失败若已明确阻止本次写入，仍须保留 VerificationFailure 的未执行提示。
    if let text = sharedFailureText(error) { return text }
    let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
    let reason = (cause as? APIError)?.temporaryFailure
      ?? (cause as? URLError).flatMap { APIError.networkError($0).temporaryFailure }
    switch reason {
    case .timeout: return "服务器暂时没有响应，" + retry
    case .offline: return "网络连接不可用，请检查网络"
    case .server: return "服务器暂时不可用，" + retry
    case .throttled: return "请求过于频繁，" + retry
    case nil: return nil
    }
  }

  /// 在后续操作指引之前保留服务端给出的原因，不拼接传输层的技术描述。
  static func serverReasonPrefix(_ error: Error) -> String {
    let message: String? = switch error {
    case APIError.serverMessage(let message), APIError.httpStatus(_, let message?, _): message
    default: nil
    }
    guard var reason = trimmedNonEmpty([message]) else { return "" }
    if let last = reason.last, !"。！？.!?".contains(last) { reason += "。" }
    return reason
  }

  static let unconfirmedWriteText = "操作结果暂时无法确认，请刷新后检查"

  private static func sharedFailureText(_ error: Error?) -> String? {
    if let failure = error as? VerificationFailure { return failure.localizedDescription }
    if let changed = error as? BackendChanged { return changed.localizedDescription }
    if let pending = error as? OwnershipUnconfirmed { return pending.localizedDescription }
    if let pending = error as? EpisodeTrialRecordsUnavailable { return pending.localizedDescription }
    let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
    guard let error = cause as? APIError else { return nil }
    switch error {
    case .backendVersionUnavailable, .writeNotSent: return error.localizedDescription
    default: return error.configurationFailure == nil ? nil : error.localizedDescription
    }
  }
}
