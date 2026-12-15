/// 方法由业务语义决定。MoviePilot 的部分写操作也使用 GET，不能从方法推断能否重发。
nonisolated enum RequestSemantics: Sendable {
  case read
  case queryPost
  case authentication(fromLoginPage: Bool)
  case mutation(method: String)

  var isMutation: Bool {
    if case .mutation = self { return true }
    return false
  }

  var httpMethod: String {
    switch self {
    case .read: "GET"
    case .queryPost, .authentication: "POST"
    case .mutation(let method): method
    }
  }
}
