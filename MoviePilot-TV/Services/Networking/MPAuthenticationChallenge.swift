import Foundation

/// 同一次 MP 响应的认证信息。文案按本地化优先级排列，旧版识别可以检查全部字段。
nonisolated struct MPAuthenticationChallenge: Sendable {
  let statusCode: Int
  let messages: [String]
  let carriesBearerChallenge: Bool

  var message: String? { messages.first }
  var apiError: APIError { .authenticationChallenge(statusCode: statusCode, message: message) }

  init(response: HTTPURLResponse, messages: [String]) {
    statusCode = response.statusCode
    self.messages = messages
    carriesBearerChallenge = response.value(forHTTPHeaderField: "WWW-Authenticate")
      .map(Self.containsBearer) ?? false
  }

  /// RFC 9110 §11.6.1。引号外的逗号可以分隔质询或参数，参数名后允许有空白再接等号。
  private static func containsBearer(_ header: String) -> Bool {
    func isBearer(_ part: Substring) -> Bool {
      let value = part.drop(while: { $0 == " " || $0 == "\t" })
      let scheme = value.prefix(while: { $0 != " " && $0 != "\t" })
      guard scheme.lowercased() == "bearer" else { return false }
      let rest = value.dropFirst(scheme.count)
      let argument = rest.drop(while: { $0 == " " || $0 == "\t" })
      return argument.isEmpty || (rest.first == " " && argument.first != "=")
    }

    var start = header.startIndex
    var quoted = false
    var escaped = false
    for index in header.indices {
      let character = header[index]
      if escaped {
        escaped = false
      } else if quoted && character == "\\" {
        escaped = true
      } else if character == "\"" {
        quoted.toggle()
      } else if !quoted && character == "," {
        if isBearer(header[start..<index]) { return true }
        start = header.index(after: index)
      }
    }
    return !quoted && isBearer(header[start...])
  }
}
