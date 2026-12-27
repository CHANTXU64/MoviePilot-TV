import Foundation

/// 系统字幕和读屏共用 ASS 的基础文字与定位。保留原始事件给自带样式，字体、字号和特效只由 libass 解释。
nonisolated enum ASSSubtitleText {
  static func isASS(codec: String) -> Bool {
    TrackFeatures.codec(codec) == "ass"
  }

  /// 与引擎默认的 ASS 画布一致。内嵌轨和外挂轨分别从各自的脚本头读取。
  static func resolution(header: String?) -> CGSize {
    let fallback = CGSize(width: 384, height: 288)
    guard let header else { return fallback }
    var width: Double?
    var height: Double?
    for line in header.split(whereSeparator: \.isNewline) {
      let pair = line.split(separator: ":", maxSplits: 1)
      guard pair.count == 2 else { continue }
      let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
      guard key == "playresx" || key == "playresy",
        let value = Double(pair[1].trimmingCharacters(in: .whitespaces)), value.isFinite, value > 0
      else { continue }
      if key == "playresx" { width = value } else { height = value }
      if let width, let height { return CGSize(width: width, height: height) }
    }
    return fallback
  }

  /// 外挂可能一次给整部片的事件。只解析进了显示时间窗的文字，暂停和时钟更新复用同一结果。
  @MainActor
  final class Event {
    nonisolated deinit {}

    let id: Int
    let raw: String
    let resolution: CGSize
    /// 引擎自己给的定位（WebVTT cue settings 等）。事件行里没有 `\pos` 时回退也用它。
    let alignment: Int?
    let position: CGPoint?
    lazy var cue = ASSSubtitleText.cue(id: id, raw: raw, resolution: resolution)
    /// 内容根本不是 ASS 事件行时（外挂按文件名标错格式）按纯文本回退，不能让整句消失。
    lazy var fallbackCue = ASSSubtitleText.plainCue(
      id: id, raw: raw, alignment: alignment, position: position)

    init(id: Int, raw: String, resolution: CGSize, alignment: Int? = nil, position: CGPoint? = nil) {
      self.id = id
      self.raw = raw
      self.resolution = resolution
      self.alignment = alignment
      self.position = position
    }
  }

  static func plainText(fromEventLine line: String) -> String? {
    cue(id: 0, raw: line, resolution: resolution(header: nil))?.text
  }

  /// libavcodec 的事件行是 ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text。
  /// 一个 cue 可能合并了多个矩形，每行的样式独立，正文里的逗号不作分隔。
  private static func cue(id: Int, raw: String, resolution: CGSize) -> SubtitleSnapshot.TextCue? {
    var spans: [SubtitleSpan] = []
    var alignment: Int?
    var position: CGPoint?
    let bounded = String(decoding: raw.utf8.prefix(64 * 1024), as: UTF8.self)
    for line in bounded.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
      guard fields.count == 9, Int(fields[0]) != nil else { continue }
      var event = Line(resolution: resolution)
      event.parse(fields[8])
      guard event.spans.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
      else { continue }
      if !spans.isEmpty { spans.append(SubtitleSpan(text: "\n")) }
      spans += event.spans
      alignment = alignment ?? event.alignment
      position = position ?? event.position
    }
    // 整句首尾的空白和换行不属于正文：行尾一个 `\N` 会多出空行，贴底的字幕被顶高一截。
    // 中间的空白要留着，ASS 用空格和 `\h` 排位置。
    guard let trimmed = edgeTrimmed(spans) else { return nil }
    return .init(id: id, spans: trimmed, alignment: alignment, position: position)
  }

  /// 跨 span 裁掉首尾空白和换行，裁空的 span 一并丢掉；全是空白时返回 nil。
  /// 与引擎解析同一行事件时的 `SubtitleRectText.edgeTrimmed` 一致，两种样式下句子的边界相同。
  private static func edgeTrimmed(_ spans: [SubtitleSpan]) -> [SubtitleSpan]? {
    var spans = spans.filter { !$0.text.isEmpty }
    func isBlank(_ span: SubtitleSpan) -> Bool { span.text.allSatisfy(\.isWhitespace) }
    guard let first = spans.firstIndex(where: { !isBlank($0) }),
      let last = spans.lastIndex(where: { !isBlank($0) })
    else { return nil }
    spans.removeSubrange((last + 1)...)
    spans.removeSubrange(..<first)
    spans[0].text = String(spans[0].text.drop(while: \.isWhitespace))
    if let end = spans[spans.count - 1].text.lastIndex(where: { !$0.isWhitespace }) {
      spans[spans.count - 1].text = String(spans[spans.count - 1].text[...end])
    }
    return spans
  }

  /// 内容不是 ASS 事件行时按纯文本处理。外挂格式由文件名标注、引擎却按真实内容解码，
  /// 标错时这里给回退，避免整句丢失；含事件行时返回 nil，仍交给 ASS 投影。
  private static func plainCue(
    id: Int, raw: String, alignment: Int?, position: CGPoint?
  ) -> SubtitleSnapshot.TextCue? {
    let bounded = String(decoding: raw.utf8.prefix(64 * 1024), as: UTF8.self)
    for line in bounded.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
      if fields.count == 9, Int(fields[0]) != nil { return nil }
    }
    let text = bounded.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    return .init(id: id, spans: [SubtitleSpan(text: text)], alignment: alignment, position: position)
  }

  private struct Line {
    let resolution: CGSize
    var spans: [SubtitleSpan] = []
    var alignment: Int?
    var position: CGPoint?
    var drawing = false
    var run = SubtitleSpan(text: "")

    mutating func parse(_ body: Substring) {
      var input = body
      while let ch = input.popFirst() {
        if ch == "{" {
          guard let end = input.firstIndex(of: "}") else {
            // 没有闭合的 `{`：libass 把它当普通文字，后面的 `\N`、`\h` 照常处理；
            // 绘图模式里后面那些字符本来就是图形指令，整段丢弃。
            if !drawing { run.text.append(ch) }
            continue
          }
          flush()
          for tag in input[..<end].split(separator: "\\", omittingEmptySubsequences: false).dropFirst() {
            apply(tag)
          }
          input = input[input.index(after: end)...]
        } else if !drawing {
          if ch == "\\", let escape = input.first {
            switch escape {
            case "N", "n": run.text.append("\n")
            case "h": run.text.append(" ")
            default:
              run.text.append(ch)
              continue
            }
            input.removeFirst()
          } else {
            run.text.append(ch)
          }
        }
      }
      flush()
    }

    mutating func flush() {
      guard !run.text.isEmpty else { return }
      spans.append(run)
      run.text = ""
    }

    mutating func apply(_ raw: Substring) {
      // libass 跳过反斜杠和标签名之间的空格与制表符，`\ an8`、`\ p1` 都成立；
      // 标签之间用空格隔开时（`\pos(1,2) \an8`）尾部也要去掉，否则整条标签会被丢掉。
      let tag = String(raw).trimmingCharacters(in: .whitespaces)
      if tag.hasPrefix("pos("), tag.last == ")" {
        let xy = tag.dropFirst(4).dropLast().split(separator: ",", omittingEmptySubsequences: false)
        guard xy.count == 2, let x = Double(xy[0].trimmingCharacters(in: .whitespaces)),
          let y = Double(xy[1].trimmingCharacters(in: .whitespaces)) else { return }
        let point = CGPoint(x: x / resolution.width, y: y / resolution.height)
        if point.x.isFinite, point.y.isFinite { position = point }
      } else if tag.hasPrefix("an"), let value = Int(tag.dropFirst(2)), (1...9).contains(value) {
        alignment = value
      } else if tag.hasPrefix("p"), tag == "p" || tag.dropFirst().first?.isLetter == false {
        // \p1 开始绘图，\p0、单独 \p 和负数结束。参数按 strtoll 读：跳过空格和制表符，允许正负号。
        // \pos 和 \pbo 不改变绘图状态。
        var rest = tag.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        var isNegative = false
        if let sign = rest.first, sign == "+" || sign == "-" {
          isNegative = sign == "-"
          rest = rest.dropFirst()
        }
        drawing = !isNegative && (Int(rest.prefix(while: \.isNumber)) ?? 0) > 0
      } else if tag.first == "r" {
        run = SubtitleSpan(text: "")
      } else if tag == "c" || tag == "1c" {
        run.color = nil
      } else if tag.hasPrefix("c&H") || tag.hasPrefix("1c&H") {
        let hex = tag.dropFirst(tag.first == "1" ? 4 : 3).prefix(while: \.isHexDigit)
        guard (1...6).contains(hex.count), let bgr = UInt32(hex, radix: 16) else { return }
        run.color = .init(
          red: UInt8(truncatingIfNeeded: bgr), green: UInt8(truncatingIfNeeded: bgr >> 8),
          blue: UInt8(truncatingIfNeeded: bgr >> 16))
      } else if let value = Int(tag.dropFirst()) {
        switch tag.first {
        case "b": run.isBold = value != 0
        case "i": run.isItalic = value != 0
        case "u": run.isUnderlined = value != 0
        case "s": run.isStruckThrough = value != 0
        default: break
        }
      }
    }
  }
}
