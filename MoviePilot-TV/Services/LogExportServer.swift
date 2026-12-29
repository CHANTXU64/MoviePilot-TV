import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import Network

/// 一个设置弹窗持有一个服务。所有连接回调和关闭操作在主线程串行交接，响应正文提前在后台生成。
/// 用局域网明文 HTTP 分享，拿到链接就能看，所以地址和令牌不能写进日志。
/// tvOS 没有本地网络隐私授权（Apple TN3179），这里也不用 Bonjour，Info.plist 不需要加权限说明。
@MainActor
final class LogExportServer: ObservableObject {
  struct Share {
    let address: String
    let image: CGImage
    let summary: String
    let warning: String?
    let deadline: ContinuousClock.Instant

    /// 弹窗上显示的网址，省去浏览器会自动补上的部分，方便手动输入。
    var shortAddress: String { String(address.dropFirst("http://".count).dropLast()) }
  }

  enum Phase {
    case preparing
    case sharing(Share)
    case ended(String)
  }

  let id = UUID()
  @Published private(set) var phase = Phase.preparing
  private let address: IPv4Address?
  private let lifetime: Duration
  private var work: Task<Void, Never>?
  private var pathMonitor: NWPathMonitor?
  private var listener: NWListener?
  private var clients: [ObjectIdentifier: (connection: NWConnection, timeout: Task<Void, Never>)] = [:]
  private var page: LogExportPage?
  private var path = ""

  init(address: IPv4Address? = nil, lifetime: Duration = .seconds(300)) {
    self.address = address
    self.lifetime = lifetime
  }

  nonisolated deinit {
    work?.cancel()
    pathMonitor?.cancel()
    listener?.cancel()
    for client in clients.values {
      client.timeout.cancel()
      client.connection.forceCancel()
    }
  }

  func start(_ request: LogExportSnapshot.Request) {
    guard work == nil else { return }
    phase = .preparing
    work = Task { [weak self] in
      do {
        let page = try await LogExportPage.prepare(request)
        try Task.checkCancellation()
        self?.listen(page)
      } catch {
        if !Task.isCancelled { self?.stop(error.localizedDescription) }
      }
    }
  }

  /// 主动关窗时立即撤销共享，保留关闭动画中的画面。只有到期或失败才显示结束页。
  func stop(_ reason: String? = nil) {
    work?.cancel()
    work = nil
    pathMonitor?.cancel()
    pathMonitor = nil
    listener?.cancel()
    listener = nil
    for client in clients.values {
      client.timeout.cancel()
      client.connection.forceCancel()
    }
    clients.removeAll()
    page = nil
    path = ""
    if let reason { phase = .ended(reason) }
  }

  private func listen(_ page: LogExportPage) {
    self.page = page
    scheduleStop(at: .now + .seconds(10), reason: "启动共享超时，请检查网络后重试。")
    if let address { return bind(address) }

    // 只取启动时的路径。局域网可以没有外网路由，不以 path.status 判断能否共享。
    let monitor = NWPathMonitor()
    pathMonitor = monitor
    monitor.pathUpdateHandler = { [weak self, weak monitor] path in
      Task { @MainActor in
        guard let self, let monitor, self.pathMonitor === monitor else { return }
        monitor.cancel()
        self.pathMonitor = nil
        let interfaces = path.availableInterfaces.filter { $0.type == .wiredEthernet || $0.type == .wifi }
        let ordered = interfaces.sorted { path.usesInterfaceType($0.type) && !path.usesInterfaceType($1.type) }
        self.bind(Self.localAddress(interfaces: ordered.map(\.name)))
      }
    }
    monitor.start(queue: .main)
  }

  private func bind(_ ip: IPv4Address?) {
    guard let ip else {
      stop("未找到局域网 IPv4 地址，请检查网络后重试。")
      return
    }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
    guard let listener = try? NWListener(using: parameters) else {
      stop("无法启动共享，请重试。")
      return
    }
    self.listener = listener
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      Task { @MainActor in
        guard let self, let listener, self.listener === listener else { return }
        switch state {
        case .ready:
          if case .preparing = self.phase { self.publish(ip: ip, port: listener.port) }
        case .failed, .cancelled:
          self.stop("共享连接已中断，请检查网络后重试。")
        case .waiting:
          if case .sharing = self.phase { self.stop("网络不可用，请重新生成二维码。") }
        default: break
        }
      }
    }
    listener.newConnectionHandler = { [weak self, weak listener] connection in
      Task { @MainActor in
        guard let self, let listener, self.listener === listener else {
          connection.cancel()
          return
        }
        self.accept(connection)
      }
    }
    listener.start(queue: .main)
  }

  private func publish(ip: IPv4Address, port: NWEndpoint.Port?) {
    guard let port, port.rawValue != 0, let page else {
      stop("无法获取共享地址，请重试。")
      return
    }
    // 共享只在局域网内开放几分钟，8 位足以防猜中，也方便手动输入。去掉了容易看混的 0、o、1、l、i。
    let characters = Array("abcdefghjkmnpqrstuvwxyz23456789")
    let token = String((0..<8).map { _ in characters[Int.random(in: characters.indices)] })
    path = "/\(token)/"
    let host = ip.rawValue.map(String.init).joined(separator: ".")
    let url = "http://\(host):\(port.rawValue)\(path)"
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(url.utf8)
    filter.correctionLevel = "M"
    guard let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
      let image = CIContext().createCGImage(code, from: code.extent)
    else {
      stop("二维码生成失败，请重试。")
      return
    }
    let deadline = ContinuousClock.now + lifetime
    scheduleStop(at: deadline, reason: "共享已到期")
    phase = .sharing(Share(
      address: url, image: image, summary: page.summary, warning: page.warning, deadline: deadline))
  }

  private func scheduleStop(at deadline: ContinuousClock.Instant, reason: String) {
    work?.cancel()
    work = Task { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      if !Task.isCancelled { self?.stop(reason) }
    }
  }

  private func accept(_ connection: NWConnection) {
    guard case .sharing(let share) = phase, ContinuousClock.now < share.deadline, clients.count < 8 else {
      connection.cancel()
      return
    }
    setTimeout(.seconds(5), for: connection)
    connection.start(queue: .main)
    receive(connection, pending: Data())
  }

  private func setTimeout(_ duration: Duration, for connection: NWConnection) {
    let id = ObjectIdentifier(connection)
    clients[id]?.timeout.cancel()
    let timeout = Task { [weak self] in
      try? await Task.sleep(for: duration)
      guard !Task.isCancelled, self?.clients.removeValue(forKey: id) != nil else { return }
      connection.forceCancel()
    }
    clients[id] = (connection, timeout)
  }

  private func close(_ connection: NWConnection) {
    guard let client = clients.removeValue(forKey: ObjectIdentifier(connection)) else { return }
    client.timeout.cancel()
    connection.cancel()
  }

  private func receive(_ connection: NWConnection, pending: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
      Task { @MainActor in
        guard let self, self.clients[ObjectIdentifier(connection)] != nil else { return }
        guard error == nil, let data, !data.isEmpty, pending.count + data.count <= 16 * 1024 else {
          self.close(connection)
          return
        }
        let header = pending + data
        guard header.range(of: Data("\r\n\r\n".utf8)) != nil else {
          if complete { self.close(connection) } else { self.receive(connection, pending: header) }
          return
        }
        guard case .sharing(let share) = self.phase, ContinuousClock.now < share.deadline, let page = self.page else {
          self.close(connection)
          return
        }
        let line = String(decoding: header.prefix { $0 != 13 }, as: UTF8.self)
        let response: Data
        switch line {
        case "GET \(self.path) HTTP/1.1", "GET \(self.path) HTTP/1.0":
          response = page.html
        case "GET \(self.path.dropLast()) HTTP/1.1", "GET \(self.path.dropLast()) HTTP/1.0":
          // 手输网址常漏掉末尾的 /，跳到带 / 的地址，网页里的相对下载链接才有效。
          let redirect = "HTTP/1.1 302 Found\r\nLocation: \(self.path)\r\nCache-Control: no-store\r\n"
          response = Data((redirect + "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8)
        case "GET \(self.path)download HTTP/1.1", "GET \(self.path)download HTTP/1.0":
          response = page.download
        default:
          response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        self.setTimeout(.seconds(30), for: connection)
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
          completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(connection) }
          })
      }
    }
  }

  private static func localAddress(interfaces: [String]) -> IPv4Address? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(first) }
    var candidates: [(name: String, ip: IPv4Address)] = []
    var cursor = list
    while let entry = cursor?.pointee {
      cursor = entry.ifa_next
      let flags = Int32(entry.ifa_flags)
      guard flags & (IFF_UP | IFF_RUNNING) == (IFF_UP | IFF_RUNNING),
        flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
        let address = entry.ifa_addr, address.pointee.sa_family == AF_INET
      else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
        nil, 0, NI_NUMERICHOST) == 0,
        let ip = IPv4Address(String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)),
        ip != .any, !ip.isLoopback, !ip.isLinkLocal {
        candidates.append((String(cString: entry.ifa_name), ip))
      }
    }
    return preferredAddress(in: candidates, interfaces: interfaces)
  }

  static func preferredAddress(
    in candidates: [(name: String, ip: IPv4Address)], interfaces: [String]
  ) -> IPv4Address? {
    for name in interfaces {
      if let match = candidates.first(where: { $0.name == name }) { return match.ip }
    }
    // 无默认路由时系统可能没有提供接口顺序，仍允许在单独的局域网内分享。
    guard interfaces.isEmpty else { return nil }
    let local = candidates.filter { $0.name.hasPrefix("en") }
    return local.min { $0.name < $1.name }?.ip
  }
}
