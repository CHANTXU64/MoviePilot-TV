import Foundation

/// ASS / SSA 字幕在应用内由 libass 绘制时，读屏和系统字幕上报要的是可读文字。
/// 引擎的 `preserveASSMarkup` 给的是 libavcodec 归一化后的事件行：
/// `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`。
/// 这里只取第 9 个字段的文字，去掉覆盖标签和绘图指令；与播放器绘制无关，可单独测试。
nonisolated enum ASSSubtitleText {

  /// libavcodec 对 ASS / SSA 都报 `ass`，部分容器也会写成 `ssa`。
  static func isASS(codec: String) -> Bool {
    let codec = codec.lowercased()
    return codec == "ass" || codec == "ssa"
  }

  /// 一条原始 ASS 事件行的可读文字；整条都是绘图指令或没有文字时返回 nil。
  static func plainText(fromEventLine line: String) -> String? {
    // 引擎一个 cue 里可能拼了同一时刻的多条事件行（每个报文矩形一条），逐条转换后按行接起来。
    let texts = line.split(separator: "\n", omittingEmptySubsequences: false)
      .compactMap(plainText(fromSingleEventLine:))
    guard !texts.isEmpty else { return nil }
    return texts.joined(separator: "\n")
  }

  private static func plainText(fromSingleEventLine line: Substring) -> String? {
    // 文字字段本身可以带逗号，所以只拆前 8 个分隔符。
    let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
    // 第一个字段是 ReadOrder；要求它像 ASS 事件行的数字，避免把普通逗号文本误当事件。
    guard fields.count == 9, Int(fields[0]) != nil else { return nil }
    let text = parse(String(fields[8]))
    let lines = text
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard !lines.isEmpty else { return nil }
    return lines.joined(separator: "\n")
  }

  /// 去掉 `{...}` 标签，把 `\N` / `\n` 换成换行、`\h` 换成空格；
  /// `\p` 非 0 后进入绘图模式，其中的字符是矢量命令，不能读出来。
  private static func parse(_ text: String) -> String {
    var output = ""
    var index = text.startIndex
    var isDrawing = false

    while index < text.endIndex {
      switch text[index] {
      case "{":
        guard let close = text[index...].firstIndex(of: "}") else { return output }
        applyTags(text[text.index(after: index)..<close], isDrawing: &isDrawing)
        index = text.index(after: close)
      case "\\":
        let next = text.index(after: index)
        guard next < text.endIndex else { return output }
        switch text[next] {
        case "N", "n": output.append("\n")
        case "h": output.append(" ")
        default: break
        }
        index = text.index(after: next)
      default:
        if !isDrawing { output.append(text[index]) }
        index = text.index(after: index)
      }
    }
    return output
  }

  /// 只关心 `\p`：`\p1` 起进入绘图模式，`\p0` 或单独的 `\p` 结束。
  /// `\r` 不结束绘图，与引擎 `formats.md` 记录的 libass 行为一致。
  private static func applyTags(_ tags: Substring, isDrawing: inout Bool) {
    var index = tags.startIndex
    while index < tags.endIndex {
      guard tags[index] == "\\" else {
        index = tags.index(after: index)
        continue
      }
      var cursor = tags.index(after: index)
      var name = ""
      while cursor < tags.endIndex, tags[cursor].isLetter {
        name.append(tags[cursor])
        cursor = tags.index(after: cursor)
      }
      if name == "p" {
        while cursor < tags.endIndex, tags[cursor] == " " {
          cursor = tags.index(after: cursor)
        }
        var digits = ""
        while cursor < tags.endIndex, tags[cursor].isNumber {
          digits.append(tags[cursor])
          cursor = tags.index(after: cursor)
        }
        isDrawing = (Int(digits) ?? 0) > 0
      }
      while cursor < tags.endIndex, tags[cursor] != "\\" {
        cursor = tags.index(after: cursor)
      }
      index = cursor
    }
  }
}
