/// 方法由业务语义决定。MoviePilot 的部分写操作也使用 GET，不能从方法推断能否重发。
nonisolated enum RequestSemantics: Sendable {
  case read
  /// 写入前复核、主动刷新等必须绕过本地 HTTP 缓存的读取。
  case freshRead
  case queryPost
  case authentication(fromLoginPage: Bool)
  case mutation(method: String)

  var isMutation: Bool {
    if case .mutation = self { return true }
    return false
  }

  var httpMethod: String {
    switch self {
    case .read, .freshRead: "GET"
    case .queryPost, .authentication: "POST"
    case .mutation(let method): method
    }
  }
}
