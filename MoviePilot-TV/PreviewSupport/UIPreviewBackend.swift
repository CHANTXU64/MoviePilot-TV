#if DEBUG
  import Foundation
  import Synchronization

  /// 一次请求。`endpoint` 是去掉 `/api/v1` 的 MoviePilot 路径，其他服务器的请求为 nil。
  nonisolated struct UIPreviewRequest: Sendable {
    let url: URL
    let method: String
    let endpoint: String?
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    init(_ request: URLRequest) {
      url = request.url!
      method = request.httpMethod ?? "GET"
      let path = url.path(percentEncoded: false)
      endpoint = path.hasPrefix("/api/v1/") ? String(path.dropFirst("/api/v1".count)) : nil
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
      headers = request.allHTTPHeaderFields ?? [:]
      body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
    }

    private static func read(_ stream: InputStream) -> Data {
      stream.open()
      defer { stream.close() }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4096)
      while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
        data.append(buffer, count: count)
      }
      return data
    }
  }

  nonisolated enum UIPreviewReply: Sendable {
    case data(Data, type: String, status: Int)
    /// SSE：每条事件之间隔一小段时间。`ends` 为 false 时发完不断开，画面停在最后一条。
    case events([Data], ends: Bool)
    /// 支持 Range 的本地文件。
    case file(URL, type: String)
    case failure(URLError.Code)
    /// 一直不回，用来看加载中的样子。
    case never
    indirect case delayed(Double, UIPreviewReply)

    static func json(_ value: Any, status: Int = 200) -> Self {
      .data(encoded(value), type: "application/json", status: status)
    }

    static func ok(_ data: Any = [String: Any](), message: String = "") -> Self {
      json(["success": true, "message": message, "data": data])
    }

    static func rejected(_ message: String) -> Self { json(["success": false, "message": message]) }

    static func http(_ status: Int, _ detail: String) -> Self { json(["detail": detail], status: status) }

    static func stream(_ events: [[String: Any]], ends: Bool = true) -> Self {
      .events(events.map(encoded), ends: ends)
    }

    static let offline = failure(.notConnectedToInternet)

    static func encoded(_ value: Any) -> Data {
      // 夹具写错时立即停下，不要让页面悄悄变成“加载失败”。
      try! JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }
  }

  /// 场景里和默认数据不同的部分。先匹配的先用；路径结尾的 `*` 表示前缀，`POST /x` 只管那种方法。
  /// MoviePilot 的路径不带 `/api/v1`，媒体服务器按原路径写，如 `/Videos/*`。
  nonisolated struct UIPreviewOverride: Sendable {
    let pattern: String
    let reply: UIPreviewReply

    func matches(_ request: UIPreviewRequest) -> Bool {
      let endpoint = request.endpoint ?? request.url.path(percentEncoded: false)
      let parts = pattern.split(separator: " ", maxSplits: 1)
      if parts.count == 2, parts[0] != request.method { return false }
      let path = parts[parts.count - 1]
      return path.hasSuffix("*") ? endpoint.hasPrefix(path.dropLast()) : endpoint == path
    }
  }

  /// 在 URL 加载系统这一层顶替 MoviePilot、Emby 和图片服务器。上面的解码、缓存、权限和版本判断都照常执行。
  nonisolated enum UIPreviewBackend {
    static let serverURL = "http://192.168.1.10:3000"
    static let mediaServerURL = "http://192.168.1.20:8096"

    private static let overrides = Mutex<[UIPreviewOverride]>([])

    /// 接管系统两种默认会话配置，之后创建的会话都不会访问真实网络。
    static func install() {
      for (original, replacement) in [
        (#selector(getter: URLSessionConfiguration.default), #selector(URLSessionConfiguration.uiPreviewDefault)),
        (#selector(getter: URLSessionConfiguration.ephemeral), #selector(URLSessionConfiguration.uiPreviewEphemeral)),
      ] {
        method_exchangeImplementations(
          class_getClassMethod(URLSessionConfiguration.self, original)!,
          class_getClassMethod(URLSessionConfiguration.self, replacement)!)
      }
      URLProtocol.registerClass(UIPreviewURLProtocol.self)
    }

    static func use(_ overrides: [UIPreviewOverride]) {
      self.overrides.withLock { $0 = overrides }
      UIPreviewMoviePilot.forgetCreatedSubscription()
    }

    static func reply(to request: UIPreviewRequest) -> UIPreviewReply {
      if let match = overrides.withLock({ $0.first { $0.matches(request) } }) { return match.reply }
      if let image = UIPreviewArtwork.reply(to: request) { return image }
      let reply = request.endpoint == nil
        ? UIPreviewEmby.reply(to: request) : UIPreviewMoviePilot.reply(to: request)
      if let reply { return reply }
      Logger.warning("[UI 预览] 没有准备这个接口的回包：\(request.method) \(request.url.absoluteString)")
      return .http(404, "Not Found")
    }
  }

  nonisolated extension URLSessionConfiguration {
    // 实现已互换，调用自己拿到的是系统原来的配置。
    @objc fileprivate class func uiPreviewDefault() -> URLSessionConfiguration { uiPreviewDefault().uiPreviewIntercepted() }
    @objc fileprivate class func uiPreviewEphemeral() -> URLSessionConfiguration {
      uiPreviewEphemeral().uiPreviewIntercepted()
    }

    private func uiPreviewIntercepted() -> URLSessionConfiguration {
      protocolClasses = [UIPreviewURLProtocol.self] + (protocolClasses ?? [])
      return self
    }
  }

  nonisolated final class UIPreviewURLProtocol: URLProtocol, @unchecked Sendable {
    private let stopped = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool {
      guard let url = request.url, let scheme = url.scheme, ["http", "https"].contains(scheme) else { return false }
      // 播放引擎在本机转封装，回环地址照常访问。
      return !["127.0.0.1", "localhost", "::1"].contains(url.host() ?? "")
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let request = UIPreviewRequest(self.request)
      DispatchQueue.global(qos: .userInitiated).async { self.send(UIPreviewBackend.reply(to: request), for: request) }
    }

    override func stopLoading() { stopped.withLock { $0 = true } }

    private func send(_ reply: UIPreviewReply, for request: UIPreviewRequest) {
      switch reply {
      case .data(let data, let type, let status):
        var headers = ["Content-Type": type, "Content-Length": "\(data.count)"]
        // App 只认带 Bearer 质询的 401，和 MoviePilot 的真实回包一样。
        if status == 401 { headers["WWW-Authenticate"] = "Bearer" }
        start(request, status: status, headers: headers)
        finish(with: data)
      case .events(let events, let ends):
        start(request, status: 200, headers: ["Content-Type": "text/event-stream"])
        send(events[...], ends: ends)
      case .file(let url, let type):
        sendFile(url, type: type, for: request)
      case .failure(let code):
        // 系统报的错误自带说明文字，有的界面会直接显示。
        let text = code == .notConnectedToInternet ? "似乎已断开与互联网的连接。" : "未能连接到服务器。"
        whileActive { $0.urlProtocol(self, didFailWithError: URLError(code, userInfo: [NSLocalizedDescriptionKey: text])) }
      case .never:
        break
      case .delayed(let seconds, let next):
        after(seconds) { self.send(next, for: request) }
      }
    }

    private func send(_ events: ArraySlice<Data>, ends: Bool) {
      guard let event = events.first else {
        if ends { whileActive { $0.urlProtocolDidFinishLoading(self) } }
        return
      }
      whileActive { $0.urlProtocol(self, didLoad: Data("data: ".utf8) + event + Data("\n\n".utf8)) }
      after(0.25) { self.send(events.dropFirst(), ends: ends) }
    }

    private func sendFile(_ file: URL, type: String, for request: UIPreviewRequest) {
      guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
        whileActive { $0.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist)) }
        return
      }
      var headers = ["Content-Type": type, "Accept-Ranges": "bytes"]
      let range = request.headers.first { $0.key.lowercased() == "range" }?.value
      guard let range, let bounds = Self.bounds(range, count: data.count) else {
        headers["Content-Length"] = "\(data.count)"
        start(request, status: 200, headers: headers)
        finish(with: request.method == "HEAD" ? Data() : data)
        return
      }
      headers["Content-Length"] = "\(bounds.count)"
      headers["Content-Range"] = "bytes \(bounds.lowerBound)-\(bounds.upperBound - 1)/\(data.count)"
      start(request, status: 206, headers: headers)
      finish(with: data.subdata(in: bounds))
    }

    private static func bounds(_ header: String, count: Int) -> Range<Int>? {
      let parts = header.replacing("bytes=", with: "").split(separator: "-", omittingEmptySubsequences: false)
      guard parts.count == 2 else { return nil }
      if parts[0].isEmpty {
        return Int(parts[1]).map { max(0, count - $0)..<count }
      }
      guard let start = Int(parts[0]), start < count else { return nil }
      return start..<min(count, (Int(parts[1]) ?? count - 1) + 1)
    }

    private func start(_ request: UIPreviewRequest, status: Int, headers: [String: String]) {
      let response = HTTPURLResponse(
        url: request.url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
      whileActive { $0.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
    }

    private func finish(with data: Data) {
      whileActive {
        $0.urlProtocol(self, didLoad: data)
        $0.urlProtocolDidFinishLoading(self)
      }
    }

    private func whileActive(_ action: (any URLProtocolClient) -> Void) {
      guard !stopped.withLock({ $0 }), let client else { return }
      action(client)
    }

    private func after(_ seconds: Double, _ action: @escaping @Sendable () -> Void) {
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: action)
    }
  }
#endif
