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
    lazy var cue = ASSSubtitleText.cue(id: id, raw: raw, resolution: resolution)

    init(id: Int, raw: String, resolution: CGSize) {
      self.id = id
      self.raw = raw
      self.resolution = resolution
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
    guard !spans.isEmpty else { return nil }
    return .init(id: id, spans: spans, alignment: alignment, position: position)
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
          guard let end = input.firstIndex(of: "}") else { break }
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

    mutating func apply(_ tag: Substring) {
      if tag.hasPrefix("pos("), tag.last == ")" {
        let xy = tag.dropFirst(4).dropLast().split(separator: ",", omittingEmptySubsequences: false)
        guard xy.count == 2, let x = Double(xy[0].trimmingCharacters(in: .whitespaces)),
          let y = Double(xy[1].trimmingCharacters(in: .whitespaces)) else { return }
        let point = CGPoint(x: x / resolution.width, y: y / resolution.height)
        if point.x.isFinite, point.y.isFinite { position = point }
      } else if tag.hasPrefix("an"), let value = Int(tag.dropFirst(2)), (1...9).contains(value) {
        alignment = value
      } else if tag.hasPrefix("p"), tag == "p" || tag.dropFirst().first?.isLetter == false {
        // \p1 开始绘图，\p0 或单独 \p 结束。\pos、\pbo 和 \r 不改变绘图状态。
        drawing = (Int(tag.dropFirst().drop(while: { $0 == " " }).prefix(while: \.isNumber)) ?? 0) > 0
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
