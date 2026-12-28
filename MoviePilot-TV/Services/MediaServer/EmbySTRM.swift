import Darwin
import Foundation
import Network

extension EmbyMediaSource {
  /// Path 是服务器解析后的片源地址。保留签名和查询顺序，不解析播放器专用的附加请求头语法。
  nonisolated static func directSTRMURL(_ raw: String) -> URL? {
    guard raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.contains("|"), !raw.contains("\\"),
      raw.rangeOfCharacter(from: .controlCharacters) == nil,
      let url = MediaServerBaseURL.httpURL(raw), url.user == nil, url.password == nil, url.fragment == nil,
      let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty,
      (1...65535).contains(url.port ?? 80)
    else { return nil }
    let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
    guard !name.isEmpty, !name.contains("%"), name != "localhost", !name.hasSuffix(".localhost") else { return nil }
    // 允许 NAS 的局域网地址。回环、链路本地和未指定地址在电视上指向另一台设备。
    if let v6 = IPv6Address(name) {
      if let v4 = v6.asIPv4 { return usable(v4) ? url : nil }
      guard v6 != .any, !v6.isLoopback, !v6.isLinkLocal, !v6.isMulticast else { return nil }
    } else {
      var ipv4 = in_addr()
      if inet_aton(name, &ipv4) == 1 {
        guard let address = IPv4Address(Data(bytes: &ipv4, count: MemoryLayout<in_addr>.size)),
          usable(address) else { return nil }
      }
    }
    return url
  }

  private nonisolated static func usable(_ address: IPv4Address) -> Bool {
    address.rawValue.first != 0 && address.rawValue.first != 127 && !address.isLinkLocal
      && !address.isMulticast && address != .broadcast
  }
}
