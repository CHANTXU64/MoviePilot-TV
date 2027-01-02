import SwiftUI

/// 阅读型 Sheet 的一段内容。
nonisolated struct ReadingBlock: Hashable, Sendable {
  nonisolated enum Style: Hashable, Sendable {
    /// 正文。
    case body
    /// 次要说明（日期、元数据、列表条目等）。
    case secondary
    /// 小节标题。
    case heading
    /// 「标签 + 值」一行：左列是加粗标签，右列是次要色的值；拆开的续片不重复标签。
    case field(label: String)
    /// 分组之间的分隔线（`text` 为空）。
    case divider
  }

  var text: AttributedString
  var style: Style
  /// false 表示上一段被拆开后的续段：前面不留段落间距。
  var startsParagraph: Bool

  init(_ text: AttributedString, style: Style = .body, startsParagraph: Bool = true) {
    self.text = text
    self.style = style
    self.startsParagraph = startsParagraph
  }

  init(_ text: String, style: Style = .body) {
    self.init(AttributedString(text), style: style)
  }

  static func field(_ label: String, _ value: String) -> ReadingBlock {
    ReadingBlock(value, style: .field(label: label))
  }

  static let divider = ReadingBlock(AttributedString(), style: .divider)
}

/// 阅读型 Sheet 的分段与焦点停靠块计算。
///
/// tvOS 的 `ScrollView` 只在焦点移到屏幕外的元素时滚动，长文必须有焦点停靠点才能往下翻；
/// 但一段一个停靠点时，「一行一段」的内容要按很多次。这里把相邻段落合成每块约 `maxLines`
/// 行的停靠块，超长段落先在句末拆成不超过一块的片段，保证每块都不会高过一屏。
nonisolated enum ReadingSheetLayout {
  static let sheetWidth: CGFloat = 1500
  static let sheetHeight: CGFloat = 900
  static let horizontalPadding: CGFloat = 72
  static let verticalPadding: CGFloat = 64
  static let sidebarWidth: CGFloat = 340
  static let columnSpacing: CGFloat = 64
  /// 每块约 9 行（`.body` 29pt 默认行距），按一下大约翻半屏。
  static let maxLinesPerChunk = 9
  /// `.body` 中文字宽约等于字号。
  static let bodyCharacterWidth: CGFloat = 29

  static func charactersPerLine(hasSidebar: Bool, sheetWidth: CGFloat = sheetWidth) -> Int {
    var width = sheetWidth - horizontalPadding * 2 - scrollTrailingPadding
    if hasSidebar { width -= sidebarWidth + columnSpacing }
    return max(1, Int(width / bodyCharacterWidth))
  }

  static let scrollTrailingPadding: CGFloat = 24
  /// 字段行左列（标签）的宽度与列间距。
  static let fieldLabelWidth: CGFloat = 170
  static let fieldSpacing: CGFloat = 24

  /// 字段行右列能放的字数：扣掉标签列。
  static func valueCharactersPerLine(_ charactersPerLine: Int) -> Int {
    let labelCharacters = Int(((fieldLabelWidth + fieldSpacing) / bodyCharacterWidth).rounded(.up))
    return max(1, charactersPerLine - labelCharacters)
  }

  /// 按空行拆段：空行（含只有空白的行）是段落边界，单个换行留在段内作为换行，
  /// 与 Web 评论正文的 `white-space: pre-line` 一致，`A\nB` 与 `A\n\nB` 显示不同。
  /// 每段去掉首尾空白；连续多个空行按一个段落间距显示。
  static func paragraphs(_ text: String) -> [String] {
    let normalized = text
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    return paragraphs(AttributedString(normalized)).map { String($0.characters) }
  }

  /// 富文本版本：保留 AniList Markdown 等富文本属性。
  static func paragraphs(_ text: AttributedString) -> [AttributedString] {
    let characters = text.characters
    var result: [AttributedString] = []
    var paragraphStart: AttributedString.Index?
    var paragraphEnd = characters.startIndex

    func flush() {
      if let start = paragraphStart, let paragraph = trimmed(text[start..<paragraphEnd]) {
        result.append(paragraph)
      }
      paragraphStart = nil
    }

    var lineStart = characters.startIndex
    while true {
      let lineEnd = characters[lineStart...].firstIndex(where: \.isNewline) ?? characters.endIndex
      if characters[lineStart..<lineEnd].contains(where: { !$0.isWhitespace }) {
        if paragraphStart == nil { paragraphStart = lineStart }
        paragraphEnd = lineEnd
      } else {
        flush()
      }
      guard lineEnd < characters.endIndex else { break }
      lineStart = characters.index(after: lineEnd)
    }
    flush()
    return result
  }

  /// 把内容分成焦点停靠块：先拆超长段落，再把相邻段落按行数预算合并。
  static func chunks(
    _ blocks: [ReadingBlock],
    charactersPerLine: Int,
    maxLines: Int = maxLinesPerChunk
  ) -> [[ReadingBlock]] {
    let perLine = max(1, charactersPerLine)
    let lineBudget = max(1, maxLines)
    func lineWidth(_ style: ReadingBlock.Style) -> Int {
      if case .field = style { return valueCharactersPerLine(perLine) }
      return perLine
    }
    let pieces = blocks.flatMap { block -> [ReadingBlock] in
      if block.style == .divider { return [block] }
      return splitLines(block.text, charactersPerLine: lineWidth(block.style), maxLines: lineBudget)
        .enumerated().map { index, text in
        ReadingBlock(
          text,
          style: block.style,
          startsParagraph: index == 0 ? block.startsParagraph : false
        )
      }
    }

    var chunks: [[ReadingBlock]] = []
    var current: [ReadingBlock] = []
    var currentLines = 0
    for piece in pieces {
      let lines = lineCount(piece.text, charactersPerLine: lineWidth(piece.style))
      if !current.isEmpty, currentLines + lines > lineBudget {
        chunks.append(current)
        current = []
        currentLines = 0
      }
      current.append(piece)
      currentLines += lines
    }
    if !current.isEmpty { chunks.append(current) }
    return chunks
  }

  /// 估算文本显示的行数：显式换行各起一行，每行再按列宽折行；空行也算一行。
  ///
  /// 行尾空白在折行处悬挂、不占显示宽度，不计入（`split` 会把断点后的空白留在片尾）；
  /// 行首缩进照常计入。
  static func lineCount(_ text: AttributedString, charactersPerLine: Int) -> Int {
    let width = max(1, charactersPerLine)
    func wrapped(_ count: Int) -> Int { max(1, (count + width - 1) / width) }
    var lines = 0
    var visible = 0
    var pendingWhitespace = 0
    for character in text.characters {
      if character.isNewline {
        lines += wrapped(visible)
        visible = 0
        pendingWhitespace = 0
      } else if character.isWhitespace {
        pendingWhitespace += 1
      } else {
        visible += pendingWhitespace + 1
        pendingWhitespace = 0
      }
    }
    return lines + wrapped(visible)
  }

  /// 把超过行数预算的文本拆成多片，每片不超过 `maxLines` 行。
  ///
  /// 先在显式换行处断开（整段传入的失败原因、日志 metadata 常是多行短文本），
  /// 断开处保留下一行的行首缩进，片内的空行原样保留；单独一行就超出预算时，再交给
  /// `split(_:maxCharacters:)` 按字数拆。各片用换行拼回去就是原文。
  static func splitLines(
    _ text: AttributedString,
    charactersPerLine: Int,
    maxLines: Int
  ) -> [AttributedString] {
    let width = max(1, charactersPerLine)
    let budget = max(1, maxLines)
    guard lineCount(text, charactersPerLine: width) > budget else { return [text] }

    let characters = text.characters
    var pieces: [AttributedString] = []
    var pieceStart: AttributedString.Index?
    var pieceEnd = characters.startIndex
    var pieceLines = 0

    func flush() {
      if let start = pieceStart {
        pieces.append(AttributedString(text[start..<pieceEnd]))
      }
      pieceStart = nil
      pieceLines = 0
    }

    // 逐行处理到最后一行为止，包括末尾换行之后的空行，各片用换行拼回去才与原文一致。
    var lineStart = characters.startIndex
    while true {
      let lineEnd = characters[lineStart...].firstIndex(where: \.isNewline) ?? characters.endIndex
      let lines = lineCount(AttributedString(text[lineStart..<lineEnd]), charactersPerLine: width)
      if lines > budget {
        flush()
        pieces.append(
          contentsOf: split(AttributedString(text[lineStart..<lineEnd]), maxCharacters: width * budget))
      } else {
        if pieceStart != nil, pieceLines + lines > budget { flush() }
        if pieceStart == nil { pieceStart = lineStart }
        pieceEnd = lineEnd
        pieceLines += lines
      }
      guard lineEnd < characters.endIndex else { break }
      lineStart = characters.index(after: lineEnd)
    }
    flush()
    return pieces
  }

  /// 把超长文本拆成不超过 `maxCharacters` 的片段，优先在句末断开；找不到句末时硬切。
  ///
  /// 不删任何字符：各片按顺序拼起来就是原文（日志、路径要能逐字核对）。断点后紧跟的空白
  /// 留在上一片末尾，下一片从非空白字符开始；片尾空白不占显示宽度。
  static func split(_ text: AttributedString, maxCharacters: Int) -> [AttributedString] {
    let limit = max(1, maxCharacters)
    let characters = text.characters
    guard characters.count > limit else { return [text] }

    var pieces: [AttributedString] = []
    var start = characters.startIndex
    while start < characters.endIndex {
      let remaining = characters.distance(from: start, to: characters.endIndex)
      if remaining <= limit {
        pieces.append(AttributedString(text[start..<characters.endIndex]))
        break
      }
      let hardEnd = characters.index(start, offsetBy: limit)
      let searchFloor = characters.index(start, offsetBy: limit / 2)
      var cut = hardEnd
      var index = hardEnd
      while index > searchFloor {
        let previous = characters.index(before: index)
        if sentenceTerminators.contains(characters[previous]) {
          cut = index
          break
        }
        index = previous
      }
      while cut < characters.endIndex, characters[cut].isWhitespace {
        cut = characters.index(after: cut)
      }
      pieces.append(AttributedString(text[start..<cut]))
      start = cut
    }
    return pieces
  }

  private static let sentenceTerminators: Set<Character> = [
    "。", "！", "？", "；", "…", ".", "!", "?", ";",
  ]

  private static func trimmed(_ substring: AttributedSubstring) -> AttributedString? {
    let characters = substring.characters
    guard let first = characters.firstIndex(where: { !$0.isWhitespace }),
      let last = characters.lastIndex(where: { !$0.isWhitespace })
    else { return nil }
    return AttributedString(substring[first...last])
  }
}

/// 阅读型 Sheet 的尺寸。
nonisolated struct ReadingSheetSize: Equatable, Sendable {
  let width: CGFloat
  let height: CGFloat

  /// 统一尺寸 1500×900。
  static let standard = ReadingSheetSize(width: ReadingSheetLayout.sheetWidth, height: ReadingSheetLayout.sheetHeight)
  /// 内容少的两栏面板（单集面板：简介通常就几行），小一号，不在屏幕中间留一大片空。
  static let compact = ReadingSheetSize(width: 1200, height: 720)
  /// 右栏底部还有文件、版本和选轨的播放面板，大一号：每项各占一行，矮了简介就没有地方。
  static let expanded = ReadingSheetSize(width: 1680, height: 960)
}

/// 统一的阅读型 Sheet：默认 1500×900（其他尺寸见 `ReadingSheetSize`），内边距 72/64，
/// 标题 `.title3` 不限行数，正文 `.body` 默认行距。
///
/// 上下内边距放在滚动内容里，滚动区本身顶到面板上下边：往下翻时文字在面板边缘被截断，
/// 不会在面板中间留一条空带。
///
/// 单栏是「标题 + 正文」；传入左栏时变成两栏，标题与正文在右栏。正文按
/// `ReadingSheetLayout.chunks` 分成焦点停靠块（关闭焦点高亮），默认焦点在第一块；左栏有主操作按钮时
/// 传 `focusesBodyByDefault: false`，由左栏自己指定默认焦点，正文放得下时不接焦点。遥控器返回键关闭。
///
/// `footer` 固定在右栏底部，不跟正文滚动：正文很短或很长时都看得到。这时正文在 `footer` 上方截断。
struct ReadingSheet<Sidebar: View, Footer: View>: View {
  let title: String?
  var titleColor: Color = .primary
  /// 正文焦点块。只在初始化时拆一次：焦点在块之间移动会重算 body，不能每次都对全文重新拆块。
  private let chunks: [[ReadingBlock]]
  let sidebar: Sidebar?
  let footer: Footer
  private var focusesBodyByDefault = true
  private var size = ReadingSheetSize.standard
  private var minimumReadingHeight: CGFloat?

  @FocusState private var focusedChunkIndex: Int?
  @State private var bodyOverflows = false
  @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn

  /// 正文接焦点只为往下翻，而且不画高亮。左栏有按钮、正文又放得下时不接，否则焦点移上去就像消失了。
  /// 开着旁白时始终能停，才读得到正文。
  private var stopsReading: Bool { focusesBodyByDefault || bodyOverflows || isVoiceOverOn }

  init(
    title: String?,
    titleColor: Color = .primary,
    blocks: [ReadingBlock],
    focusesBodyByDefault: Bool = true,
    size: ReadingSheetSize = .standard,
    minimumReadingHeight: CGFloat? = nil,
    @ViewBuilder sidebar: () -> Sidebar,
    @ViewBuilder footer: () -> Footer
  ) {
    self.title = title
    self.titleColor = titleColor
    self.chunks = Self.chunks(for: blocks, hasSidebar: true, sheetWidth: size.width)
    self.focusesBodyByDefault = focusesBodyByDefault
    self.size = size
    self.sidebar = sidebar()
    self.minimumReadingHeight = minimumReadingHeight
    self.footer = footer()
  }

  var body: some View {
    HStack(alignment: .top, spacing: ReadingSheetLayout.columnSpacing) {
      // 两栏各是一个焦点区：左栏的按钮在底部、正文焦点块在右上，不分区时从正文往左按找不到按钮。
      if let sidebar {
        sidebar
          .frame(width: ReadingSheetLayout.sidebarWidth, alignment: .topLeading)
          .frame(maxHeight: .infinity, alignment: .topLeading)
          .padding(.vertical, ReadingSheetLayout.verticalPadding)
          .focusSection()
      }

      // 底栏可能暂时没有内容，这时正文一直铺到面板底边。`rows` 只用来判断有没有内容：
      // 它放进下面两种候选布局会被当成同一份，尺寸重复上报，所以显示仍用 `footer`。
      Group(subviews: footer) { rows in
        VStack(alignment: .leading, spacing: 0) {
          // 底栏优先取内容所需的高度，避免两块可滚动区域平分空间。正文至少保留指定的阅读高度。
          reading(aboveFooter: !rows.isEmpty)
            .frame(minHeight: minimumReadingHeight.map { $0 + ReadingSheetLayout.verticalPadding })
          if !rows.isEmpty {
            let footer = VStack(alignment: .leading, spacing: 0) { self.footer }
              .padding(.bottom, ReadingSheetLayout.verticalPadding)
            if minimumReadingHeight != nil {
              ViewThatFits(in: .vertical) {
                footer.fixedSize(horizontal: false, vertical: true)
                // 左右多留一点，聚焦放大的行不会被滚动区裁掉。
                ScrollView(.vertical) { footer.padding(.horizontal, 20) }
                  .padding(.horizontal, -20)
              }
              .layoutPriority(1)
            } else {
              footer
            }
          }
        }
      }
      .focusSection()
    }
    .padding(.horizontal, ReadingSheetLayout.horizontalPadding)
    .sheetPanelFrame(width: size.width, height: size.height)
    // 修饰符一直挂着、只换默认值：左栏按钮在面板开着时出现或消失，内容不重建，正在读的滚动位置和焦点不丢。
    // 不由正文接默认焦点时给 nil（不偏向任何一块），交给左栏自己指定。
    .defaultFocus($focusedChunkIndex, focusesBodyByDefault ? 0 : nil)
  }

  private func reading(aboveFooter: Bool) -> some View {
    ScrollView(.vertical, showsIndicators: false) {
      VStack(alignment: .leading, spacing: 0) {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
          Text(title)
            .font(.title3.bold())
            .foregroundStyle(titleColor)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 24)
        }

        ForEach(Array(chunks.enumerated()), id: \.offset) { chunkIndex, chunk in
          VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(chunk.enumerated()), id: \.offset) { blockIndex, block in
              blockView(block)
                .padding(
                  .top,
                  chunkIndex == 0 && blockIndex == 0 ? 0 : spacing(before: block)
                )
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
          .focusable(stopsReading)
          .focusEffectDisabled()
          .focused($focusedChunkIndex, equals: chunkIndex)
          .accessibilityElement(children: .combine)
        }
      }
      .padding(.top, ReadingSheetLayout.verticalPadding)
      .padding(.bottom, aboveFooter ? 8 : ReadingSheetLayout.verticalPadding)
      .padding(.trailing, ReadingSheetLayout.scrollTrailingPadding)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onScrollGeometryChange(for: Bool.self) {
      $0.contentSize.height > $0.containerSize.height
    } action: { _, overflows in
      bodyOverflows = overflows
    }
  }

  private static func chunks(
    for blocks: [ReadingBlock], hasSidebar: Bool, sheetWidth: CGFloat = ReadingSheetLayout.sheetWidth
  ) -> [[ReadingBlock]] {
    ReadingSheetLayout.chunks(
      blocks.isEmpty ? [ReadingBlock("（暂无内容）", style: .secondary)] : blocks,
      charactersPerLine: ReadingSheetLayout.charactersPerLine(hasSidebar: hasSidebar, sheetWidth: sheetWidth)
    )
  }

  /// 空片（拆块时落单的空行）显示为一行空白，与 `lineCount` 把空行算一行一致。
  private static func displayText(_ text: AttributedString) -> AttributedString {
    text.characters.isEmpty ? AttributedString(" ") : text
  }

  @ViewBuilder
  private func blockView(_ block: ReadingBlock) -> some View {
    switch block.style {
    case .body:
      Text(Self.displayText(block.text))
        .font(.body)
        .modifier(ReadingTextLayout())
    case .secondary:
      Text(Self.displayText(block.text))
        .font(.body)
        .foregroundStyle(.secondary)
        .modifier(ReadingTextLayout())
    case .heading:
      Text(Self.displayText(block.text))
        .font(.headline)
        .modifier(ReadingTextLayout())
    case .field(let label):
      HStack(alignment: .firstTextBaseline, spacing: ReadingSheetLayout.fieldSpacing) {
        Text(block.startsParagraph ? label : "")
          .font(.body.bold())
          .frame(width: ReadingSheetLayout.fieldLabelWidth, alignment: .leading)
        Text(Self.displayText(block.text))
          .font(.body)
          .foregroundStyle(.secondary)
          .modifier(ReadingTextLayout())
      }
    case .divider:
      Divider()
    }
  }

  private func spacing(before block: ReadingBlock) -> CGFloat {
    guard block.startsParagraph else { return 0 }
    switch block.style {
    case .heading: return 36
    case .divider: return 24
    default: return 18
    }
  }
}

extension ReadingSheet where Footer == EmptyView {
  init(
    title: String?,
    titleColor: Color = .primary,
    blocks: [ReadingBlock],
    focusesBodyByDefault: Bool = true,
    size: ReadingSheetSize = .standard,
    @ViewBuilder sidebar: () -> Sidebar
  ) {
    self.init(
      title: title, titleColor: titleColor, blocks: blocks, focusesBodyByDefault: focusesBodyByDefault, size: size,
      sidebar: sidebar, footer: { EmptyView() })
  }
}

extension ReadingSheet where Sidebar == EmptyView, Footer == EmptyView {
  /// 单栏：标题 + 正文。
  init(title: String?, titleColor: Color = .primary, blocks: [ReadingBlock]) {
    self.title = title
    self.titleColor = titleColor
    self.chunks = Self.chunks(for: blocks, hasSidebar: false)
    self.sidebar = nil
    self.footer = EmptyView()
  }
}

private struct ReadingTextLayout: ViewModifier {
  func body(content: Content) -> some View {
    content
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
  }
}
