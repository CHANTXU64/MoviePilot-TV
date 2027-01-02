import Foundation

/// 解析 M3U 播放列表：`#EXTINF` 的属性、`#EXTGRP`、`#EXTVLCOPT` 请求头，以及地址后面用 `|` 带的请求头。
nonisolated enum M3UPlaylistParser {
  static func parse(_ data: Data, baseURL: URL) throws -> LiveTVPlaylist {
    guard let text = decode(data) else { throw LiveTVSourceError.notPlaylist }
    return try parse(text, baseURL: baseURL)
  }

  static func parse(_ text: String, baseURL: URL) throws -> LiveTVPlaylist {
    guard text.contains("#EXTM3U") || text.contains("#EXTINF") else { throw LiveTVSourceError.notPlaylist }
    guard !text.contains("#EXT-X-TARGETDURATION"), !text.contains("#EXT-X-STREAM-INF") else {
      throw LiveTVSourceError.singleStream
    }

    var guideURLs: [URL] = []
    var channels: [LiveTVChannel] = []
    var positions: [String: Int] = [:]
    var entry: Entry?
    var replayDefaults: [String: String] = [:]

    for rawLine in text.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingPrefix("\u{FEFF}").trimmingCharacters(in: .whitespaces)
      if line.isEmpty { continue }
      if let rest = line.removingTag("#EXTM3U") {
        let values = attributes(in: rest).values
        replayDefaults = values.filter { $0.key.hasPrefix("catchup") }
        let addresses = ["x-tvg-url", "url-tvg", "tvg-url"].compactMap { values[$0] }.first ?? ""
        guideURLs += addresses.split(separator: ",").compactMap { address in
          guard let value = nonEmpty(String(address)) else { return nil }
          // 旧列表有省略协议的「主机/路径」写法，独立文件名和相对路径按列表地址解析。
          if value.firstMatch(of: #/^(?:[a-zA-Z0-9-]+\.)+[a-zA-Z0-9-]+(?::\d+)?\//#) != nil
            || value.firstMatch(of: #/^[a-zA-Z0-9-]+:\d+\//#) != nil {
            return LiveTVPlaylistAddress.url(from: value)
          }
          return resourceURL(value, baseURL: baseURL)
        }
      } else if let rest = line.removingTag("#EXTINF:") {
        let (values, name) = attributes(in: rest)
        entry = Entry(values: values, name: name, baseURL: baseURL)
        entry?.replay = LiveTVReplay(attributes: replayDefaults.merging(values) { _, own in own })
      } else if let rest = line.removingTag("#EXTGRP:") {
        if entry?.group == nil { entry?.group = nonEmpty(String(rest)) }
      } else if let rest = line.removingTag("#EXTVLCOPT:") {
        let parts = rest.split(separator: "=", maxSplits: 1)
        if parts.count == 2 { entry?.setHeader(String(parts[0]), String(parts[1])) }
      } else if !line.hasPrefix("#"), let current = entry {
        entry = nil
        guard let name = current.name, var stream = stream(from: line, headers: current.headers, baseURL: baseURL)
        else { continue }
        // 有些列表用第一个频道的地址显示更新时间，不把这条提示当成频道。
        if current.group?.contains("更新时间") == true,
          name.wholeMatch(of: #/\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(:\d{2})?/#) != nil { continue }
        stream.replay = current.replay
        let key = LiveTVNameMatching.keys(for: name).exact
        let id = "\(current.group ?? "")\u{1F}\(key.isEmpty ? name : key)"
        if let position = positions[id] {
          if !channels[position].streams.contains(where: {
            $0.url == stream.url && $0.headers == stream.headers && $0.replay == stream.replay
          }) {
            channels[position].streams.append(stream)
          }
        } else {
          positions[id] = channels.count
          channels.append(LiveTVChannel(
            id: id, name: name, groups: current.groups, logo: current.logo,
            guideID: current.guideID, guideName: current.guideName, streams: [stream]))
        }
      }
    }
    guard !channels.isEmpty else { throw LiveTVSourceError.emptyPlaylist }
    return LiveTVPlaylist(channels: channels, guideURLs: guideURLs)
  }

  private static func resourceURL(_ text: String, baseURL: URL) -> URL? {
    guard let value = nonEmpty(text), let url = URL(string: value, relativeTo: baseURL)?.absoluteURL else { return nil }
    return MediaServerBaseURL.httpURL(url.absoluteString)
  }

  private struct Entry {
    var name: String?
    var group: String?
    var logo: URL?
    var guideID: String?
    var guideName: String?
    var headers: [String: String] = [:]
    var replay: LiveTVReplay?

    init(values: [String: String], name: String, baseURL: URL) {
      guideID = values["tvg-id"].flatMap(nonEmpty)
      guideName = values["tvg-name"].flatMap(nonEmpty)
      self.name = nonEmpty(name) ?? guideName
      group = values["group-title"].flatMap(nonEmpty)
      logo = values["tvg-logo"].flatMap { resourceURL($0, baseURL: baseURL) }
      for key in ["http-user-agent", "http-referrer"] {
        if let value = values[key] { setHeader(key, value) }
      }
    }

    /// iptv-org 用「Undefined」表示没有分类。
    var groups: [String] {
      (group ?? "").split(separator: ";").compactMap { nonEmpty(String($0)) }.filter { $0 != "Undefined" }
    }

    mutating func setHeader(_ option: String, _ value: String) {
      guard let header = M3UPlaylistParser.header(for: option), let value = nonEmpty(value) else { return }
      headers[header] = value
    }
  }

  private static func header(for option: String) -> String? {
    switch option.lowercased() {
    case "http-user-agent", "user-agent": "User-Agent"
    case "http-referrer", "http-referer", "referrer", "referer": "Referer"
    case "http-origin", "origin": "Origin"
    case "cookie": "Cookie"
    default: nil
    }
  }

  private static func stream(from line: String, headers: [String: String], baseURL: URL) -> LiveTVStream? {
    var headers = headers
    let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
    var address = String(parts[0])
    if parts.count == 2 {
      for pair in parts[1].split(separator: "&") {
        let option = pair.split(separator: "=", maxSplits: 1).map(String.init)
        if option.count == 2, let header = header(for: option[0]) {
          headers[header] = option[1].removingPercentEncoding ?? option[1]
        }
      }
    }
    // 国内列表常见的写法：地址后面用 `$` 带上线路名。
    var label: String?
    if let dollar = address.lastIndex(of: "$") {
      let suffix = address[address.index(after: dollar)...]
      // $ 也是合法 URL 字符。只有中文线路名或明确跟在媒体文件名后面的标记才拆出。
      let prefix = address[..<dollar]
      let followsFile = !prefix.contains("?") && !prefix.contains("#")
        && [".m3u8", ".ts", ".mp4", ".flv"].contains(where: prefix.lowercased().hasSuffix)
      if !suffix.isEmpty, !suffix.contains(where: { "/?&=.#%".contains($0) }),
        followsFile || suffix.unicodeScalars.contains(where: { $0.properties.isIdeographic })
      {
        label = String(suffix)
        address = String(address[..<dollar])
      }
    }
    guard !address.isEmpty, let url = URL(string: address, relativeTo: baseURL)?.absoluteURL,
      let scheme = url.scheme?.lowercased(), ["http", "https", "rtsp", "rtmp", "rtmps", "udp", "rtp", "srt"].contains(scheme),
      url.host?.isEmpty == false
    else { return nil }
    return LiveTVStream(url: url, label: label, headers: headers)
  }

  /// 拆出 `键="值"`，直到引号外的第一个逗号；逗号后面是频道名（频道名自己可以有逗号）。
  private static func attributes(in line: Substring) -> (values: [String: String], name: String) {
    var values: [String: String] = [:]
    let bytes = line.utf8
    let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), space = UInt8(ascii: " ")
    var index = bytes.startIndex
    var keyStart = index
    while index < bytes.endIndex {
      switch bytes[index] {
      case comma:
        return (values, String(line[bytes.index(after: index)...]))
      case space, UInt8(ascii: "\t"):
        index = bytes.index(after: index)
        keyStart = index
      case UInt8(ascii: "="):
        let key = line[keyStart..<index].lowercased()
        index = bytes.index(after: index)
        if index < bytes.endIndex, bytes[index] == quote {
          let start = bytes.index(after: index)
          guard let close = bytes[start...].firstIndex(of: quote) else {
            // 少了一个引号，只能把最后一个逗号后面当名字。
            let name = line.lastIndex(of: ",").map { line[line.index(after: $0)...] } ?? ""
            return (values, String(name))
          }
          values[key] = String(line[start..<close])
          index = bytes.index(after: close)
        } else {
          let end = bytes[index...].firstIndex { $0 == comma || $0 == space } ?? bytes.endIndex
          values[key] = String(line[index..<end])
          index = end
        }
        keyStart = index
      default:
        index = bytes.index(after: index)
      }
    }
    return (values, "")
  }

  private static func nonEmpty(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? nil : trimmed
  }

  /// 国内的列表有些是 GBK 编码。
  private static func decode(_ data: Data) -> String? {
    if let text = String(data: data, encoding: .utf8) { return text }
    let encoding = CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    return String(data: data, encoding: String.Encoding(rawValue: encoding))
  }
}

nonisolated extension String {
  /// 行首是这条指令时返回后面的内容；有的列表把指令写成小写。
  fileprivate func removingTag(_ tag: String) -> Substring? {
    guard let range = range(of: tag, options: [.caseInsensitive, .anchored]) else { return nil }
    return self[range.upperBound...]
  }
}
