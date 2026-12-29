import Foundation

/// 网页、复制和 TXT 用同一份正文。局域网 HTTP 下浏览器通常不开放 Clipboard API，
/// 复制只能用 `execCommand`，失败时提示手动复制。
nonisolated struct LogExportPage: Sendable {
  let summary: String
  let warning: String?
  let html: Data
  let download: Data

  @concurrent
  static func prepare(_ request: LogExportSnapshot.Request) async throws -> Self {
    let snapshot = try await request.load()
    try Task.checkCancellation()
    return Self(snapshot: snapshot)
  }

  private init(snapshot: LogExportSnapshot) {
    let size = ByteCountFormatter.string(fromByteCount: Int64(snapshot.text.utf8.count), countStyle: .file)
    summary = "\(snapshot.summary) · \(size)"
    warning = snapshot.warning
    let warningHTML = warning.map { "<p class=\"warning\">\(Self.escape($0))</p>" } ?? ""
    download = Self.response(
      type: "text/plain", body: snapshot.text, attachment: snapshot.filename)
    html = Self.response(type: "text/html", body: """
      <!doctype html>
      <html lang="zh-CN">
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>MoviePilot-TV 日志</title>
      <style>
        :root { color-scheme: light dark; font: 16px system-ui,sans-serif }
        body { margin: 0 auto; max-width: 72rem; padding: 0 16px }
        header { position: sticky; top: 0; background: Canvas; padding: 16px 0 12px; border-bottom: 1px solid #8886 }
        h1 { font-size: 20px; margin: 0 }
        p { margin: 6px 0 0; font-size: 14px }
        .warning { color: #943e00; font-weight: 600; white-space: pre-line }
        @media (prefers-color-scheme: dark) { .warning { color: #ffb470 } }
        nav { display: flex; gap: 12px; margin-top: 14px }
        button,a { flex: 1; padding: 11px 0; border-radius: 10px; font: inherit; text-align: center;
                   cursor: pointer; text-decoration: none; border: 1px solid #8888 }
        button { -webkit-appearance: none; appearance: none; color: CanvasText; background: Canvas }
        a { background: #1361cb; border-color: transparent; color: white }
        pre { white-space: pre-wrap; overflow-wrap: anywhere; user-select: text; -webkit-user-select: text;
              font: 14px/1.6 ui-monospace,monospace }
        #status:empty { display: none }
      </style>
      <header>
        <h1>MoviePilot-TV 日志</h1>
        <p>\(Self.escape(summary))</p>
        \(warningHTML)
        <nav>
          <button id="copy" hidden>复制全部</button>
          <a href="download" download>下载 TXT</a>
        </nav>
        <p id="status" role="status"></p>
      </header>
      <pre id="log">\(Self.escape(snapshot.text))</pre>
      <script>
        const button = document.getElementById('copy');
        button.hidden = false;
        button.onclick = () => {
          const range = document.createRange();
          range.selectNodeContents(document.getElementById('log'));
          const selection = window.getSelection();
          selection.removeAllRanges();
          selection.addRange(range);
          let copied = false;
          try { copied = document.execCommand('copy'); } catch {}
          if (copied) selection.removeAllRanges();
          document.getElementById('status').textContent = copied
            ? '已复制' : '请长按正文手动复制，或下载 TXT。';
        };
      </script>
      </html>
      """)
  }

  private static func escape(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.utf8.count)
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": result += "&amp;"
      case "<": result += "&lt;"
      case ">": result += "&gt;"
      case "\"": result += "&quot;"
      case "'": result += "&#39;"
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  private static func response(type: String, body: String, attachment: String? = nil) -> Data {
    var header = "HTTP/1.1 200 OK\r\nContent-Type: \(type); charset=utf-8\r\n"
    if let attachment {
      header += "Content-Disposition: attachment; filename=\"\(attachment)\"\r\n"
    }
    header += "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n"
    header += "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
    var response = Data(header.utf8)
    response.append(contentsOf: body.utf8)
    return response
  }
}
