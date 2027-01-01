import Foundation

/// 截取独占一行起始、按同级缩进闭合的 Swift 代码块，避免匹配到其他入口的同名调用。
func sourceBlock(startingWith declaration: String, in source: String) -> String? {
  let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
  guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(declaration) }) else { return nil }
  let closing = String(lines[start].prefix(while: \.isWhitespace)) + "}"
  guard let end = lines[(start + 1)...].firstIndex(where: { $0 == closing }) else { return nil }
  return lines[start...end].joined(separator: "\n")
}

func containsTokensInOrder(
  _ source: some StringProtocol,
  _ tokens: [String]
) -> Bool {
  let source = String(source)
  var searchStart = source.startIndex
  for token in tokens {
    guard let range = source.range(of: token, range: searchStart..<source.endIndex) else {
      return false
    }
    searchStart = range.upperBound
  }
  return true
}

func containsTrimmedLineSequence(
  _ source: some StringProtocol,
  _ expectedLines: [String]
) -> Bool {
  let sourceLines = String(source)
    .split(separator: "\n")
    .map { $0.trimmingCharacters(in: .whitespaces) }
  let expectedLines = expectedLines.map { $0.trimmingCharacters(in: .whitespaces) }
  guard !expectedLines.isEmpty, expectedLines.count <= sourceLines.count else { return false }

  for start in 0...(sourceLines.count - expectedLines.count) {
    if Array(sourceLines[start..<(start + expectedLines.count)]) == expectedLines {
      return true
    }
  }
  return false
}
