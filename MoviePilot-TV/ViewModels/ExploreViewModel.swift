import Combine
import Foundation
import SwiftUI

// MARK: - 插件筛选
nonisolated struct PluginFilterOption: Hashable, Identifiable {
  let value: JSONValue
  let title: String

  var id: JSONValue { value }
}

nonisolated struct PluginFilterControl: Hashable, Identifiable {
  enum Kind: Hashable {
    case choice
    case multiChoice
    case text
    case number
    case toggle
  }

  let field: String
  let label: String
  let kind: Kind
  let options: [PluginFilterOption]
  let showExpressions: [String]
  let rangeBounds: [JSONValue]?

  var id: String { field }

  func isVisible(in values: [String: JSONValue]) -> Bool {
    showExpressions.allSatisfy {
      PluginFilterExpression.evaluate($0, values: values) ?? true
    }
  }

  func selectionValue(from storedValue: JSONValue) -> JSONValue {
    guard rangeBounds != nil else { return storedValue }
    return storedValue.arrayValue?.first ?? storedValue
  }

  func storedValue(for selection: JSONValue) -> JSONValue {
    guard let upperBound = rangeBounds?.last else { return selection }
    return .array([selection, upperBound])
  }
}

nonisolated enum PluginFilterControlParser {
  static func parse(_ nodes: [JSONValue]) -> [PluginFilterControl] {
    var controls: [PluginFilterControl] = []
    nodes.forEach {
      collect($0, inheritedLabel: nil, inheritedVisibility: [], controls: &controls)
    }
    var seenFields = Set<String>()
    return controls.filter {
      seenFields.insert($0.field + "|" + $0.showExpressions.joined(separator: "|")).inserted
    }
  }

  private static func collect(
    _ node: JSONValue,
    inheritedLabel: String?,
    inheritedVisibility: [String],
    controls: inout [PluginFilterControl]
  ) {
    guard let object = node.objectValue else { return }
    let component = object["component"]?.stringValue ?? ""
    let props = object["props"]?.objectValue ?? [:]
    let children = object["content"]?.arrayValue ?? []
    let prop: ([String]) -> JSONValue? = { names in
      names.lazy.compactMap { name in
        props.first(where: { $0.key.lowercased() == name.lowercased() })?.value
      }.first
    }
    let localLabel = prop(["label"])?.stringValue ?? inheritedLabel
    var visibility = inheritedVisibility
    if let localVisibility = prop(["show", "v-show"])?.stringValue {
      visibility.append(localVisibility)
    }
    let field =
      prop(["model", "v-model", "modelvalue", "modelValue"])?.stringValue
      ?? prop(["name"])?.stringValue
      ?? object["model"]?.stringValue

    if let field {
      let lower = component.lowercased()
      var options = collectOptions(
        from: children + (prop(["items"])?.arrayValue ?? [])
      )
      let kind: PluginFilterControl.Kind
      var rangeBounds: [JSONValue]?
      switch lower {
      case "vchipgroup", "vradiogroup", "vselect", "vcombobox":
        if isMultiSelect(props) {
          kind = .multiChoice
        } else {
          kind = options.isEmpty ? .text : .choice
        }
      case "vtextfield":
        kind = props["type"]?.stringValue?.lowercased() == "number" ? .number : .text
      case "vnumberinput":
        kind = .number
      case "vswitch":
        kind = .toggle
      case "vrangeslider":
        kind = .choice
        options = rangeOptions(from: props)
        if let lowerBound = options.first?.value, let upperBound = options.last?.value {
          rangeBounds = [lowerBound, upperBound]
        }
      default:
        return
      }
      controls.append(
        PluginFilterControl(
          field: field,
          label: localLabel ?? field,
          kind: kind,
          options: options,
          showExpressions: visibility,
          rangeBounds: rangeBounds
        ))
      return
    }

    var siblingLabel = localLabel
    children.forEach {
      if let label = firstLabel(in: $0) {
        siblingLabel = label
      }
      collect($0, inheritedLabel: siblingLabel, inheritedVisibility: visibility, controls: &controls)
    }
  }

  private static func isMultiSelect(_ props: [String: JSONValue]) -> Bool {
    guard let value = props.first(where: { $0.key.lowercased() == "multiple" })?.value else {
      return false
    }
    switch value {
    case .bool(let flag):
      return flag
    case .string(let text):
      return text.lowercased() == "true"
    case .int(let number):
      return number != 0
    default:
      return false
    }
  }

  private static func rangeOptions(from props: [String: JSONValue]) -> [PluginFilterOption] {
    func number(_ name: String) -> Double? {
      guard let value = props.first(where: { $0.key.lowercased() == name })?.value else {
        return nil
      }
      switch value {
      case .int(let number): return Double(number)
      case .double(let number): return number
      case .string(let text): return Double(text)
      default: return nil
      }
    }
    guard let min = number("min"), let max = number("max"), max >= min,
      min.isFinite, max.isFinite else { return [] }
    let step = number("step") ?? 1
    guard step.isFinite, step > 0 else { return [] }
    let rawSteps = (max - min) / step
    guard rawSteps.isFinite, rawSteps >= 0, rawSteps <= 999 else { return [] }
    let steps = Int(rawSteps.rounded(.down)) + 1
    var options: [PluginFilterOption] = []
    var previous: JSONValue?
    for index in 0..<steps {
      let value = min + Double(index) * step
      let isInteger = value.rounded() == value && value.magnitude < 9e15
      let json: JSONValue = isInteger ? .int(Int(value)) : .double(value)
      if json == previous { continue }
      let title: String = isInteger ? String(Int(value)) : String(value)
      options.append(PluginFilterOption(value: json, title: title))
      previous = json
    }
    return options
  }

  private static func firstLabel(in node: JSONValue) -> String? {
    guard let object = node.objectValue else { return nil }
    if object["component"]?.stringValue?.lowercased() == "vlabel" {
      return object["text"]?.stringValue
    }
    return (object["content"]?.arrayValue ?? []).lazy.compactMap { firstLabel(in: $0) }.first
  }

  /// 收集筛选项，并按 `JSONValue` first-wins 去重。
  ///
  /// F-135：`PluginFilterOption.id` 直接取 `value`，`ExploreView` 又用同一个 `value` 作
  /// `Picker` 的 tag —— 一个 value 同时充当「身份」与「取值」。插件若在两个标签上声明同一个
  /// value，就会同时产生重复 ID 和重复 tag，`ForEach` 的 diff 与焦点随之不稳定。
  /// 这里在输入边界按「先声明者胜」消重，让 value 重新能唯一地充当身份；
  /// 刻意**不**给 option 引入独立 ID 层 —— 那会改动 `PickerOption`/`PluginFilterOption`
  /// 的语义面并牵动全部调用点，代价大于收益。
  private static func collectOptions(from nodes: [JSONValue]) -> [PluginFilterOption] {
    var seen = Set<JSONValue>()
    return collectOptionsInDeclarationOrder(from: nodes).filter {
      seen.insert($0.value).inserted
    }
  }

  /// 按声明顺序展开选项，不去重 —— 去重只在 `collectOptions` 的入口做一次，
  /// 这样层级间重复（父级与子级声明同一个 value）也能被同一遍扫描消掉。
  private static func collectOptionsInDeclarationOrder(
    from nodes: [JSONValue]
  ) -> [PluginFilterOption] {
    nodes.flatMap { node -> [PluginFilterOption] in
      guard let object = node.objectValue else {
        switch node {
        case .string, .int, .double, .bool:
          return [PluginFilterOption(value: node, title: node.queryString ?? "")]
        case .null, .array, .object:
          return []
        }
      }
      let component = object["component"]?.stringValue?.lowercased()
      let props = object["props"]?.objectValue ?? [:]
      if ["vchip", "vradio"].contains(component), let value = props["value"] {
        return [
          PluginFilterOption(
            value: value,
            title: object["text"]?.queryString
              ?? props["label"]?.queryString
              ?? value.queryString ?? ""
          )
        ]
      }
      if let value = object["value"] ?? props["value"] {
        let title =
          object["title"]?.queryString
          ?? object["text"]?.queryString
          ?? object["label"]?.queryString
          ?? props["title"]?.queryString
          ?? props["label"]?.queryString
          ?? value.queryString ?? ""
        return [PluginFilterOption(value: value, title: title)]
      }
      return collectOptionsInDeclarationOrder(from: object["content"]?.arrayValue ?? [])
    }
  }
}

// MARK: - 动态显隐表达式

nonisolated enum PluginFilterExpression {
  static func evaluate(_ expression: String, values: [String: JSONValue]) -> Bool? {
    var source = expression.trimmingCharacters(in: .whitespacesAndNewlines)
    if source.hasPrefix("{{"), source.hasSuffix("}}") {
      source = String(source.dropFirst(2).dropLast(2))
    }
    guard !source.isEmpty else { return nil }
    var lexer = Lexer(source)
    var parser = Parser(lexer: &lexer, values: values)
    guard let result = parser.parse() else { return nil }
    return result.isTruthy
  }

  private struct Token: Equatable {
    enum Kind: Equatable {
      case identifier, string, number, boolean, null
      case bang, andAnd, orOr, eq, neq, lparen, rparen, invalid
    }

    let kind: Kind
    let text: String
  }

  private struct Lexer {
    private let source: [Character]
    private var index = 0

    init(_ source: String) {
      self.source = Array(source)
    }

    mutating func next() -> Token? {
      while index < source.count, source[index].isWhitespace {
        index += 1
      }
      guard index < source.count else { return nil }
      let char = source[index]
      switch char {
      case "(":
        index += 1
        return Token(kind: .lparen, text: "(")
      case ")":
        index += 1
        return Token(kind: .rparen, text: ")")
      case "!":
        if peek(offset: 1) == "=" {
          index += 2
          return Token(kind: .neq, text: "!=")
        }
        index += 1
        return Token(kind: .bang, text: "!")
      case "=":
        if peek(offset: 1) == "=" {
          index += 2
          return Token(kind: .eq, text: "==")
        }
        index += 1
        return Token(kind: .invalid, text: "=")
      case "&":
        guard peek(offset: 1) == "&" else {
          index += 1
          return Token(kind: .invalid, text: "&")
        }
        index += 2
        return Token(kind: .andAnd, text: "&&")
      case "|":
        guard peek(offset: 1) == "|" else {
          index += 1
          return Token(kind: .invalid, text: "|")
        }
        index += 2
        return Token(kind: .orOr, text: "||")
      case "'", "\"":
        return readString(quote: char)
      default:
        if char.isNumber || char == "-" {
          return readNumber()
        }
        if char.isLetter || char == "_" {
          return readIdentifier()
        }
        return Token(kind: .invalid, text: String(char))
      }
    }

    private func peek(offset: Int) -> Character? {
      let target = index + offset
      guard target < source.count else { return nil }
      return source[target]
    }

    private mutating func readString(quote: Character) -> Token? {
      var text = ""
      index += 1
      while index < source.count {
        let char = source[index]
        if char == quote {
          index += 1
          return Token(kind: .string, text: text)
        }
        if char == "\\", index + 1 < source.count {
          index += 1
          text.append(source[index])
        } else {
          text.append(char)
        }
        index += 1
      }
      return nil
    }

    private mutating func readNumber() -> Token? {
      let start = index
      if source[index] == "-" {
        index += 1
      }
      while index < source.count, source[index].isNumber {
        index += 1
      }
      if index < source.count, source[index] == ".",
        index + 1 < source.count, source[index + 1].isNumber {
        index += 1
        while index < source.count, source[index].isNumber {
          index += 1
        }
      }
      return Token(kind: .number, text: String(source[start..<index]))
    }

    private mutating func readIdentifier() -> Token? {
      let start = index
      while index < source.count,
        source[index].isLetter || source[index].isNumber
          || source[index] == "_" || source[index] == "." || source[index] == "-" {
        index += 1
      }
      let text = String(source[start..<index])
      switch text {
      case "true", "false":
        return Token(kind: .boolean, text: text)
      case "null":
        return Token(kind: .null, text: text)
      default:
        return Token(kind: .identifier, text: text)
      }
    }
  }

  private struct Parser {
    private var lexer: Lexer
    private let values: [String: JSONValue]
    private var current: Token?

    init(lexer: inout Lexer, values: [String: JSONValue]) {
      self.lexer = lexer
      self.values = values
      advance()
    }

    mutating func parse() -> JSONValue? {
      guard let result = parseOr() else { return nil }
      guard current == nil else { return nil }
      return result
    }

    private mutating func advance() {
      current = lexer.next()
    }

    private mutating func parseOr() -> JSONValue? {
      guard var result = parseAnd() else { return nil }
      while current?.kind == .orOr {
        advance()
        guard let rhs = parseAnd() else { return nil }
        result = .bool(result.isTruthy || rhs.isTruthy)
      }
      return result
    }

    private mutating func parseAnd() -> JSONValue? {
      guard var result = parseComparison() else { return nil }
      while current?.kind == .andAnd {
        advance()
        guard let rhs = parseComparison() else { return nil }
        result = .bool(result.isTruthy && rhs.isTruthy)
      }
      return result
    }

    private mutating func parseComparison() -> JSONValue? {
      guard let lhs = parseNot() else { return nil }
      guard current?.kind == .eq || current?.kind == .neq else { return lhs }
      let isEqualOperator = current?.kind == .eq
      advance()
      guard let rhs = parseNot() else { return nil }
      return .bool(isEqualOperator ? isEqual(lhs, rhs) : !isEqual(lhs, rhs))
    }

    private mutating func parseNot() -> JSONValue? {
      if current?.kind == .bang {
        advance()
        guard let operand = parseNot() else { return nil }
        return .bool(!operand.isTruthy)
      }
      return parsePrimary()
    }

    private mutating func parsePrimary() -> JSONValue? {
      guard let token = current else { return nil }
      switch token.kind {
      case .lparen:
        advance()
        guard let value = parseOr() else { return nil }
        guard current?.kind == .rparen else { return nil }
        advance()
        return value
      case .string:
        advance()
        return .string(token.text)
      case .number:
        advance()
        if let int = Int(token.text) {
          return .int(int)
        }
        if let double = Double(token.text) {
          return .double(double)
        }
        return nil
      case .boolean:
        advance()
        return .bool(token.text == "true")
      case .null:
        advance()
        return .null
      case .identifier:
        advance()
        return values[token.text] ?? .null
      case .eq, .neq, .bang, .andAnd, .orOr, .rparen, .invalid:
        return nil
      }
    }

    private func isEqual(_ a: JSONValue, _ b: JSONValue) -> Bool {
      switch (a, b) {
      case (.int(let x), .double(let y)):
        return Double(x) == y
      case (.double(let x), .int(let y)):
        return x == Double(y)
      default:
        return a == b
      }
    }
  }
}

// MARK: - 内容包装
enum ExploreContent {
  case media(Paginator<MediaInfo>)
  case shares(Paginator<SubscribeShare>)
}

/// 来源可用范围策略，与是否加载媒体结果（loadsResults）无关。
nonisolated enum ExploreSourcePolicy: Sendable {
  /// 探索页：权限 + 用户显隐 + 用户排序。
  case browse
  /// 设置-数据源与顺序：全部来源 + 用户排序（含已隐藏，供列表展示）。
  case contentSettings
  /// 主屏配置：全部来源、默认顺序，不应用探索页显隐与排序。
  case topShelf
}

/// 插件目录在本次进入编辑页后的状态。
nonisolated enum SourceCatalogState: Sendable {
  case idle
  case loading
  case loaded
  case failed
}

// MARK: - ViewModel
@MainActor
class ExploreViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var configuration: ExploreConfiguration
  private let loadsResults: Bool
  private let sourcePolicy: ExploreSourcePolicy
  var selectedSource: DiscoverSource {
    get { configuration.selectedSource }
    set { configuration.selectedSource = newValue }
  }
  var selectedType: DiscoverMediaType {
    get { configuration.selectedType }
    set { configuration.selectedType = newValue }
  }
  @Published private(set) var availableSources: [DiscoverSource] = []
  @Published private(set) var sourceVisibility: [String: Bool] = [:]
  @Published private(set) var sourceOrder: [String] = []
  /// 来源目录最近一次刷新状态：探索页据此显示加载中或可重试的失败页。
  @Published private(set) var sourceCatalogState: SourceCatalogState = .idle
  /// 来源编辑会话编号：数据源与顺序页、探索页重试换编号后由 `.task(id:)` 重新请求目录。
  @Published private(set) var editingSessionID = 0
  /// 已保存默认对应的请求路径：路径相同说明内容相同，探索页据此显示「已是默认」。
  @Published private(set) var storedDefaultAPIPath = ExploreConfiguration().apiPath

  // TheMovieDb 筛选参数
  var tmdbSortBy: String {
    get { configuration.tmdbSortBy }
    set { configuration.tmdbSortBy = newValue }
  }
  var tmdbGenre: String {
    get { configuration.tmdbGenre }
    set { configuration.tmdbGenre = newValue }
  }
  var tmdbLanguage: String {
    get { configuration.tmdbLanguage }
    set { configuration.tmdbLanguage = newValue }
  }
  var tmdbVoteAverage: Int {
    get { configuration.tmdbVoteAverage }
    set { configuration.tmdbVoteAverage = newValue }
  }
  var tmdbVoteCount: Int {
    get { configuration.tmdbVoteCount }
    set { configuration.tmdbVoteCount = newValue }
  }

  // 豆瓣筛选参数
  var doubanSort: String {
    get { configuration.doubanSort }
    set { configuration.doubanSort = newValue }
  }
  var doubanCategory: String {
    get { configuration.doubanCategory }
    set { configuration.doubanCategory = newValue }
  }
  var doubanZone: String {
    get { configuration.doubanZone }
    set { configuration.doubanZone = newValue }
  }
  var doubanYear: String {
    get { configuration.doubanYear }
    set { configuration.doubanYear = newValue }
  }

  // Bangumi 筛选参数
  var bangumiCat: String {
    get { configuration.bangumiCat }
    set { configuration.bangumiCat = newValue }
  }
  var bangumiSort: String {
    get { configuration.bangumiSort }
    set { configuration.bangumiSort = newValue }
  }
  var bangumiYear: String {
    get { configuration.bangumiYear }
    set { configuration.bangumiYear = newValue }
  }

  // AniList 筛选参数
  var anilistSort: String {
    get { configuration.anilistSort }
    set { configuration.anilistSort = newValue }
  }
  var anilistGenre: String {
    get { configuration.anilistGenre }
    set { configuration.anilistGenre = newValue }
  }
  var anilistFormat: String {
    get { configuration.anilistFormat }
    set { configuration.anilistFormat = newValue }
  }
  var anilistSeason: String {
    get { configuration.anilistSeason }
    set { configuration.anilistSeason = newValue }
  }
  var anilistYear: Int {
    get { configuration.anilistYear }
    set { configuration.anilistYear = newValue }
  }
  var anilistStatus: String {
    get { configuration.anilistStatus }
    set { configuration.anilistStatus = newValue }
  }
  var anilistCountry: String {
    get { configuration.anilistCountry }
    set { configuration.anilistCountry = newValue }
  }

  // 插件筛选参数
  var pluginFilterValues: [String: JSONValue] {
    get { configuration.pluginFilterValues }
    set { configuration.pluginFilterValues = newValue }
  }
  @Published private(set) var pluginFilterControls: [PluginFilterControl] = []

  // 热门订阅筛选参数
  var popularSortBy: String {
    get { configuration.popularSortBy }
    set { configuration.popularSortBy = newValue }
  }
  var popularGenre: String {
    get { configuration.popularGenre }
    set { configuration.popularGenre = newValue }
  }
  var popularMinRating: Int {
    get { configuration.popularMinRating }
    set { configuration.popularMinRating = newValue }
  }

  // 订阅分享筛选参数
  var shareSortBy: String {
    get { configuration.shareSortBy }
    set { configuration.shareSortBy = newValue }
  }
  var shareGenre: String {
    get { configuration.shareGenre }
    set { configuration.shareGenre = newValue }
  }
  var shareMinRating: Int {
    get { configuration.shareMinRating }
    set { configuration.shareMinRating = newValue }
  }

  // 数据状态
  @Published private(set) var paginator: Paginator<MediaInfo>?
  @Published var selectedShare: SubscribeShare?
  @Published var forkToShow: Int?

  private let apiService: APIService

  private var cancellables = Set<AnyCancellable>()
  private var paginatorCancellable: AnyCancellable?
  private var extraSourceSnapshot: [DiscoverSourceDescriptor] = []
  private var hasCompletedFirstSourceLoad = false

  nonisolated static let visibilityDefaultsKey = "MP_EXPLORE_VISIBILITY"
  nonisolated static let orderDefaultsKey = "MP_EXPLORE_ORDER"
  nonisolated static let defaultConfigurationKey = "MP_EXPLORE_DEFAULT"
  nonisolated static let defaultPendingKey = "MP_EXPLORE_DEFAULT_PENDING"

  /// 上次触发 Paginator 重建的 "sourceID\0path" 键，用于在 sink 内代替
  /// removeDuplicates 做去重（元组不满足 Equatable 协议，无法直接入链）。
  private var lastPaginatorReloadKey: String?

  /// 冷启动回退前保存的插件配置；目录确认且用户没改过时恢复。
  private var pluginConfigurationAwaitingCatalog: (configuration: ExploreConfiguration, userEditCount: Int)?

  /// 本次激活里用户真实修改配置的次数；目录同步与默认恢复不计入。
  private var userEditCount = 0
  private var programmaticConfigurationDepth = 0

  /// 包裹程序化配置写入：目录同步、默认恢复、来源解析都不算用户编辑。
  private func applyingProgrammatically(_ body: () -> Void) {
    programmaticConfigurationDepth += 1
    defer { programmaticConfigurationDepth -= 1 }
    body()
  }

  init(
    apiService: APIService = .shared,
    configuration: ExploreConfiguration = ExploreConfiguration(),
    loadsResults: Bool = true,
    sourcePolicy: ExploreSourcePolicy = .browse
  ) {
    self.apiService = apiService
    self.configuration = configuration
    self.loadsResults = loadsResults
    self.sourcePolicy = sourcePolicy
    $configuration
      .sink { [weak self] _ in
        guard let self, self.programmaticConfigurationDepth == 0 else { return }
        self.userEditCount += 1
      }
      .store(in: &cancellables)
    loadLocalConfig()
    pluginFilterControls = PluginFilterControlParser.parse(configuration.selectedSource.descriptor?.filter_ui ?? [])
    applySources()
    guard loadsResults else { return }
    // 独立配置草稿不订阅结果加载；普通探索继续按条件刷新分页器。
    $configuration
      // 使用 debounce 来防止快速连续的 UI 更新导致多次加载
      // 例如，当 onSourceChanged 重置多个属性时
      .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
      // 携带 source owner 一起作为去重键：仅按路径去重会吞掉
      // "不同来源、拼出相同路径"的切换，导致旧 Paginator（捕获旧
      // source 语义）继续服务新选中的来源。removeDuplicates 要求元素
      // 遵循 Equatable 协议（元组不满足），故在 sink 内按上一对键手动去重。
      .map { [unowned self] _ in (sourceID: self.selectedSource.id, path: self.buildApiPath()) }
      .sink { [unowned self] ownerAndPath in
        // debounce 陈旧触发时来源可能已被隐藏或从插件目录移除。插件默认在目录确认前不建
        // 分页器，避免冷启动直接请求存下来的旧接口；内置来源不受影响。
        guard self.sourceVisibility[ownerAndPath.sourceID] != false,
          self.isSelectedPluginInCatalog,
          self.availableSources.contains(where: { $0.id == ownerAndPath.sourceID })
        else {
          // 选中的来源暂时不能取数：不要继续展示上一个来源的结果网格。
          if let reloadKey = self.lastPaginatorReloadKey,
            !reloadKey.hasPrefix("\(self.selectedSource.id)\u{0}")
          {
            self.teardownPaginator()
          }
          return
        }
        let reloadKey = "\(ownerAndPath.sourceID)\u{0}\(ownerAndPath.path)"
        guard self.lastPaginatorReloadKey != reloadKey else { return }
        self.lastPaginatorReloadKey = reloadKey
        self.setupPaginator(for: ownerAndPath.path)
      }
      .store(in: &cancellables)

  }

  // MARK: - TheMovieDb 字典

  static let tmdbMovieSortDict: [(key: String, value: String)] = [
    ("popularity.desc", "热度降序"),
    ("popularity.asc", "热度升序"),
    ("release_date.desc", "上映日期降序"),
    ("release_date.asc", "上映日期升序"),
    ("vote_average.desc", "评分降序"),
    ("vote_average.asc", "评分升序"),
  ]

  static let tmdbTvSortDict: [(key: String, value: String)] = [
    ("popularity.desc", "热度降序"),
    ("popularity.asc", "热度升序"),
    ("first_air_date.desc", "首播日期降序"),
    ("first_air_date.asc", "首播日期升序"),
    ("vote_average.desc", "评分降序"),
    ("vote_average.asc", "评分升序"),
  ]

  static let tmdbMovieGenreDict: [(key: String, value: String)] = [
    ("12", "冒险"),
    ("14", "奇幻"),
    ("16", "动画"),
    ("18", "剧情"),
    ("27", "恐怖"),
    ("28", "动作"),
    ("35", "喜剧"),
    ("36", "历史"),
    ("37", "西部"),
    ("53", "惊悚"),
    ("80", "犯罪"),
    ("99", "纪录片"),
    ("878", "科幻"),
    ("9648", "悬疑"),
    ("10402", "音乐"),
    ("10749", "爱情"),
    ("10751", "家庭"),
    ("10752", "战争"),
    ("10770", "电视电影"),
  ]

  static let tmdbTvGenreDict: [(key: String, value: String)] = [
    ("16", "动画"),
    ("18", "剧情"),
    ("35", "喜剧"),
    ("37", "西部"),
    ("80", "犯罪"),
    ("99", "纪录片"),
    ("9648", "悬疑"),
    ("10751", "家庭"),
    ("10759", "动作冒险"),
    ("10762", "儿童"),
    ("10763", "新闻"),
    ("10764", "真人秀"),
    ("10765", "科幻/奇幻"),
    ("10766", "肥皂剧"),
    ("10767", "脱口秀"),
    ("10768", "战争/政治"),
  ]

  static let tmdbLanguageDict: [(key: String, value: String)] = [
    ("zh", "中文"),
    ("en", "英语"),
    ("ja", "日语"),
    ("ko", "韩语"),
    ("fr", "法语"),
    ("de", "德语"),
    ("es", "西班牙语"),
    ("it", "意大利语"),
    ("ru", "俄语"),
    ("pt", "葡萄牙语"),
    ("ar", "阿拉伯语"),
    ("hi", "印地语"),
    ("th", "泰语"),
  ]

  // MARK: - 豆瓣字典

  static let doubanSortDict: [(key: String, value: String)] = [
    ("U", "综合排序"),
    ("R", "首播时间"),
    ("T", "近期热度"),
    ("S", "高分优先"),
  ]

  static let doubanCategoryDict: [(key: String, value: String)] = [
    ("喜剧", "喜剧"),
    ("爱情", "爱情"),
    ("动作", "动作"),
    ("科幻", "科幻"),
    ("动画", "动画"),
    ("悬疑", "悬疑"),
    ("犯罪", "犯罪"),
    ("惊悚", "惊悚"),
    ("冒险", "冒险"),
    ("音乐", "音乐"),
    ("历史", "历史"),
    ("奇幻", "奇幻"),
    ("恐怖", "恐怖"),
    ("战争", "战争"),
    ("传记", "传记"),
    ("歌舞", "歌舞"),
    ("武侠", "武侠"),
    ("情色", "情色"),
    ("灾难", "灾难"),
    ("西部", "西部"),
    ("纪录片", "纪录片"),
    ("短片", "短片"),
  ]

  static let doubanZoneDict: [(key: String, value: String)] = [
    ("华语", "华语"),
    ("欧美", "欧美"),
    ("韩国", "韩国"),
    ("日本", "日本"),
    ("中国大陆", "中国大陆"),
    ("美国", "美国"),
    ("中国香港", "中国香港"),
    ("中国台湾", "中国台湾"),
    ("英国", "英国"),
    ("法国", "法国"),
    ("德国", "德国"),
    ("意大利", "意大利"),
    ("西班牙", "西班牙"),
    ("印度", "印度"),
    ("泰国", "泰国"),
    ("俄罗斯", "俄罗斯"),
    ("加拿大", "加拿大"),
    ("澳大利亚", "澳大利亚"),
    ("爱尔兰", "爱尔兰"),
    ("瑞典", "瑞典"),
    ("巴西", "巴西"),
    ("丹麦", "丹麦"),
  ]

  static var doubanYearDict: [(key: String, value: String)] {
    var years: [(key: String, value: String)] = []
    let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
    // 近6年
    for i in 0..<6 {
      let year = String(currentYear - i)
      years.append((key: year, value: year))
    }
    // 年代
    years.append(contentsOf: [
      (key: "2020年代", value: "2020年代"),
      (key: "2010年代", value: "2010年代"),
      (key: "2000年代", value: "2000年代"),
      (key: "90年代", value: "90年代"),
      (key: "80年代", value: "80年代"),
      (key: "70年代", value: "70年代"),
      (key: "60年代", value: "60年代"),
    ])
    return years
  }

  // MARK: - Bangumi 字典

  static let bangumiCatDict: [(key: String, value: String)] = [
    ("0", "其他"),
    ("1", "TV"),
    ("2", "OVA"),
    ("3", "电影"),
    ("5", "WEB"),
  ]

  static let bangumiSortDict: [(key: String, value: String)] = [
    ("rank", "排名"),
    ("date", "日期"),
  ]

  static var bangumiYearDict: [(key: String, value: String)] {
    let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
    return (0..<10).map { i in
      let year = String(currentYear - i)
      return (key: year, value: year)
    }
  }

  // MARK: - AniList 字典

  static let anilistSortDict: [(key: String, value: String)] = [
    ("POPULARITY_DESC", "热门优先"),
    ("TRENDING_DESC", "趋势优先"),
    ("SCORE_DESC", "评分优先"),
    ("START_DATE_DESC", "最新开播"),
  ]

  static let anilistGenreDict: [(key: String, value: String)] = [
    ("Action", "动作"),
    ("Adventure", "冒险"),
    ("Comedy", "喜剧"),
    ("Drama", "剧情"),
    ("Fantasy", "奇幻"),
    ("Horror", "恐怖"),
    ("Mahou Shoujo", "魔法少女"),
    ("Mecha", "机甲"),
    ("Music", "音乐"),
    ("Mystery", "悬疑"),
    ("Psychological", "心理"),
    ("Romance", "爱情"),
    ("Sci-Fi", "科幻"),
    ("Slice of Life", "日常"),
    ("Sports", "运动"),
    ("Supernatural", "超自然"),
    ("Thriller", "惊悚"),
  ]

  static let anilistFormatDict: [(key: String, value: String)] = [
    ("TV", "TV"),
    ("TV_SHORT", "短篇 TV"),
    ("MOVIE", "剧场版"),
    ("OVA", "OVA"),
    ("ONA", "ONA"),
    ("SPECIAL", "特别篇"),
    ("MUSIC", "音乐"),
  ]

  static let anilistSeasonDict: [(key: String, value: String)] = [
    ("WINTER", "冬季"), ("SPRING", "春季"), ("SUMMER", "夏季"), ("FALL", "秋季"),
  ]

  static var anilistYearDict: [(key: Int, value: String)] {
    let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
    return (0..<15).map { (currentYear - $0, String(currentYear - $0)) }
  }

  static let anilistStatusDict: [(key: String, value: String)] = [
    ("RELEASING", "连载中"), ("FINISHED", "已完结"), ("NOT_YET_RELEASED", "未播出"),
  ]

  static let anilistCountryDict: [(key: String, value: String)] = [
    ("JP", "日本"), ("CN", "中国大陆"), ("KR", "韩国"), ("TW", "中国台湾"),
  ]

  // MARK: - Popular & Share 字典
  static let popularSortDict: [(key: String, value: String)] = [
    ("count", "热度"),
    ("time", "时间"),
    ("rating", "评分"),
  ]

  static let shareSortDict: [(key: String, value: String)] = [
    ("count", "热度"),
    ("time", "时间"),
    ("rating", "评分"),
  ]

  // MARK: - 计算属性

  var currentSortDict: [(key: String, value: String)] {
    switch selectedSource {
    case .themoviedb:
      return selectedType == .movies ? Self.tmdbMovieSortDict : Self.tmdbTvSortDict
    case .douban:
      return Self.doubanSortDict
    case .bangumi:
      return Self.bangumiSortDict
    case .anilist:
      return Self.anilistSortDict
    case .popular:
      return Self.popularSortDict
    case .subscriptionShare:
      return Self.shareSortDict
    case .custom:
      return []
    }
  }

  var currentGenreDict: [(key: String, value: String)] {
    switch selectedSource {
    case .themoviedb, .popular:
      return selectedType == .movies ? Self.tmdbMovieGenreDict : Self.tmdbTvGenreDict
    case .subscriptionShare:
      var seen = Set<String>()
      return (Self.tmdbMovieGenreDict + Self.tmdbTvGenreDict).filter {
        seen.insert($0.key).inserted
      }
    case .douban:
      return Self.doubanCategoryDict
    case .bangumi:
      return Self.bangumiCatDict
    case .anilist:
      return Self.anilistGenreDict
    case .custom:
      return []
    }
  }

  // MARK: - API 路径构建

  func buildApiPath() -> String { configuration.apiPath }

  nonisolated static func appendingQuery(to path: String, values: [String: JSONValue]) -> String {
    ExploreConfiguration.appendingQuery(to: path, values: values)
  }

  nonisolated static func popularSubscriptionKey(_ item: MediaInfo) -> String {
    let structuredPrefix =
      item.mediaid_prefix.flatMap { $0.isEmpty ? nil : $0 }
      ?? item.source.flatMap { $0.isEmpty ? nil : $0 }

    let mediaID: String
    if let id = item.media_id, !id.isEmpty, let prefix = structuredPrefix {
      mediaID = "\(prefix == "themoviedb" ? "tmdb" : prefix):\(id)"
    } else if let id = item.tmdb_id, id != 0 {
      mediaID = "tmdb:\(id)"
    } else if let id = item.douban_id, !id.isEmpty {
      mediaID = "douban:\(id)"
    } else if let id = item.bangumi_id, id != 0 {
      mediaID = "bangumi:\(id)"
    } else if let id = item.anilist_id, id != 0 {
      mediaID = "anilist:\(id)"
    } else {
      mediaID = "\(item.mediaid_prefix ?? "media"):\(item.title ?? "")"
    }

    return "\(item.source ?? "unknown"):\(mediaID):season:\(item.season.map(String.init) ?? "all")"
  }

  // MARK: - 数据加载

  private func setupPaginator(for path: String) {
    paginator?.cancel()
    paginatorCancellable?.cancel()
    guard apiService.canAccess(.discovery) else {
      paginator = nil
      return
    }

    var seenKeys = Set<String>()
    let source = selectedSource
    guard source != .subscriptionShare || apiService.canAccess(.subscribe) else {
      paginator = nil
      return
    }

    let newPaginator = Paginator<MediaInfo>(
      threshold: 24,
      fetcher: { @MainActor [apiService, source, path] page in
        switch source {
        case .subscriptionShare:
          let shares = try await apiService.fetchSubscriptionShares(path: path, page: page)
          return shares.map { $0.toMediaInfo() }
        case .themoviedb, .douban, .bangumi, .anilist, .popular, .custom:
          return try await apiService.fetchRecommend(path: path, page: page)
        }
      },
      processor: { @MainActor currentItems, newItems in
        let uniqueNewItems: [MediaInfo]
        if source == .popular {
          uniqueNewItems = newItems.filter {
            seenKeys.insert(Self.popularSubscriptionKey($0)).inserted
          }
        } else if source == .subscriptionShare {
          uniqueNewItems = MediaInfo.deduplicateSubscriptionShareMedia(
            newItems,
            existingKeys: &seenKeys
          )
        } else {
          uniqueNewItems = MediaInfo.deduplicate(newItems, existingKeys: &seenKeys)
        }
        if uniqueNewItems.isEmpty {
          return false
        }
        currentItems.append(contentsOf: uniqueNewItems)
        return true
      },
      imageWarmer: apiService.imageWarmer,
      imageWarmURLsProvider: { item in
        [item.imageURLs.poster].compactMap(\.self)
      },
      onReset: { @MainActor in
        seenKeys.removeAll()
      }
    )
    paginator = newPaginator

    paginatorCancellable = newPaginator.objectWillChange
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }

    Task {
      await newPaginator.refresh()
    }
  }

  // MARK: - 重置筛选器

  /// 用户在选择器手动切换来源：重置为新来源的默认筛选。
  /// 程序化恢复/解析默认直接写 selectedSource，不走这里，避免重置已恢复的配置。
  func selectSource(_ source: DiscoverSource) {
    let previous = selectedSource
    guard source != previous else { return }
    selectedSource = source
    onSourceChanged(from: previous)
  }

  func onSourceChanged(from previousSource: DiscoverSource? = nil) {
    applyingProgrammatically { applySourceDefaults(from: previousSource) }
  }

  /// 切换/解析来源后的默认筛选重建；属于程序化写入，不计入用户编辑。
  private func applySourceDefaults(from previousSource: DiscoverSource? = nil) {
    let preservesPluginValues =
      previousSource?.id == selectedSource.id
      && previousSource?.descriptor?.filter_params == selectedSource.descriptor?.filter_params

    let previousPluginValues = pluginFilterValues
    configuration = ExploreConfiguration(source: selectedSource)
    if preservesPluginValues { pluginFilterValues = previousPluginValues }
    if let descriptor = selectedSource.descriptor {
      if !preservesPluginValues {
        pluginFilterValues = descriptor.filter_params
      }
      pluginFilterControls = PluginFilterControlParser.parse(descriptor.filter_ui)
    } else {
      pluginFilterValues = [:]
      pluginFilterControls = []
    }
  }

  func onTypeChanged() {
    // 与 Web 端 TheMovieDbView/DoubanView 对齐：切换后只做成员归一化，
    // 保留新类型字典仍接受的共有值，只清掉/回落新类型不接受的独占值。
    switch selectedSource {
    case .themoviedb:
      if !currentSortDict.contains(where: { $0.key == tmdbSortBy }) {
        tmdbSortBy = "popularity.desc"
      }
      if !currentGenreDict.contains(where: { $0.key == tmdbGenre }) {
        tmdbGenre = ""
      }
    case .popular:
      if !currentGenreDict.contains(where: { $0.key == popularGenre }) {
        popularGenre = ""
      }
    default:
      // Douban category/Bangumi cat/AniList genre 等字典不随类型变化，无需清理
      break
    }
  }

  func restoreConfiguration(_ saved: ExploreConfiguration) {
    applyingProgrammatically {
      configuration = saved
      pluginFilterControls = PluginFilterControlParser.parse(saved.selectedSource.descriptor?.filter_ui ?? [])
      applySources()
    }
  }

  // MARK: - 本地显隐/顺序/默认配置

  nonisolated static func storedVisibility(defaults: UserDefaults = .standard) -> [String: Bool] {
    guard let data = defaults.data(forKey: visibilityDefaultsKey) else { return [:] }
    return (try? JSONDecoder().decode([String: Bool].self, from: data)) ?? [:]
  }

  nonisolated static func storedOrder(defaults: UserDefaults = .standard) -> [String] {
    guard let data = defaults.data(forKey: orderDefaultsKey) else { return [] }
    return (try? JSONDecoder().decode([String].self, from: data)) ?? []
  }

  nonisolated static func storedDefaultConfiguration(defaults: UserDefaults = .standard) -> ExploreConfiguration? {
    guard let data = defaults.data(forKey: defaultConfigurationKey) else { return nil }
    return try? JSONDecoder().decode(ExploreConfiguration.self, from: data)
  }

  /// 保存默认配置；`markPending` 为 false 时表示当前页面已经生效，不再排队应用一次。
  nonisolated static func saveDefaultConfiguration(
    _ configuration: ExploreConfiguration, markPending: Bool = true, defaults: UserDefaults = .standard
  ) {
    guard let data = try? JSONEncoder().encode(configuration) else { return }
    defaults.set(data, forKey: defaultConfigurationKey)
    if markPending {
      defaults.set(true, forKey: defaultPendingKey)
    } else {
      defaults.removeObject(forKey: defaultPendingKey)
    }
  }

  /// 插件来源必须由本次目录确认过才允许保存；内置来源始终可保存。
  var canSaveCurrentConfigurationAsDefault: Bool {
    guard selectedSource.descriptor != nil else { return true }
    return sourceCatalogState == .loaded && isSelectedPluginInCatalog
  }

  /// 把正在看的来源/类型/筛选存为默认；当前页面已经生效，不需要再排队应用。
  func saveCurrentConfigurationAsDefault(defaults: UserDefaults = .standard) {
    guard canSaveCurrentConfigurationAsDefault else { return }
    Self.saveDefaultConfiguration(configuration, markPending: false, defaults: defaults)
    storedDefaultAPIPath = configuration.apiPath
    // 用户已经明确保存了当前配置，目录恢复后不再还原旧插件默认。
    pluginConfigurationAwaitingCatalog = nil
  }

  /// 正在看的内容就是已保存的默认（没保存过时按初始默认比较）。
  var isCurrentConfigurationDefault: Bool {
    configuration.apiPath == storedDefaultAPIPath
  }

  /// 恢复初始默认（内置 TheMovieDb / 电影）：标记待应用，下次进入探索页时生效。
  nonisolated static func resetDefaultConfiguration(defaults: UserDefaults = .standard) {
    saveDefaultConfiguration(ExploreConfiguration(), defaults: defaults)
    // 「恢复初始默认」要立刻生效：默认来源若被用户隐藏，一并重新启用。
    var visibility = storedVisibility(defaults: defaults)
    visibility[DiscoverSource.themoviedb.id] = true
    if let data = try? JSONEncoder().encode(visibility) {
      defaults.set(data, forKey: visibilityDefaultsKey)
    }
  }

  /// 只有请求真正使用电影/电视剧类型的来源才在摘要里显示类型。
  nonisolated static func configurationSummary(_ configuration: ExploreConfiguration) -> String {
    switch configuration.selectedSource {
    case .themoviedb, .douban, .popular:
      return "\(configuration.selectedSource.title) · \(configuration.selectedType.rawValue)"
    case .bangumi, .anilist, .subscriptionShare, .custom:
      return configuration.selectedSource.title
    }
  }

  /// 读取待应用的默认配置但不消费；能否应用由调用方按当前目录/显隐判定。
  nonisolated static func pendingDefault(defaults: UserDefaults = .standard) -> ExploreConfiguration? {
    guard defaults.bool(forKey: defaultPendingKey),
      let config = storedDefaultConfiguration(defaults: defaults)
    else { return nil }
    return config
  }

  nonisolated static func clearPendingDefault(defaults: UserDefaults = .standard) {
    defaults.removeObject(forKey: defaultPendingKey)
  }

  /// 探索页 VM：冷启动读取持久化默认。供 StateObject autoclosure 延迟到首次使用才解码。
  static func makeBrowseViewModel(apiService: APIService = .shared) -> ExploreViewModel {
    let saved = storedDefaultConfiguration()
    return ExploreViewModel(
      apiService: apiService,
      configuration: saved ?? ExploreConfiguration()
    )
  }

  func saveSourceVisibility(_ config: [String: Bool]) {
    sourceVisibility = config
    if let data = try? JSONEncoder().encode(config) {
      UserDefaults.standard.set(data, forKey: Self.visibilityDefaultsKey)
    }
    applySources()
  }

  func saveSourceOrder(_ reorderedVisible: [String]) {
    let merged = ContentOrdering.persistOrder(stored: sourceOrder, reorderedVisible: reorderedVisible)
    sourceOrder = merged
    if let data = try? JSONEncoder().encode(merged) {
      UserDefaults.standard.set(data, forKey: Self.orderDefaultsKey)
    }
    applySources()
  }

  func resetSourceOrder() {
    sourceOrder = []
    UserDefaults.standard.removeObject(forKey: Self.orderDefaultsKey)
    applySources()
  }

  private func loadLocalConfig() {
    sourceVisibility = Self.storedVisibility()
    sourceOrder = Self.storedOrder()
    // 设置里「恢复初始默认」会改掉已保存的默认，回到探索页时重新读取。
    let defaultPath = (Self.storedDefaultConfiguration() ?? ExploreConfiguration()).apiPath
    if storedDefaultAPIPath != defaultPath {
      storedDefaultAPIPath = defaultPath
    }
  }

  /// 当前显示的来源是否已是默认顺序（没有保存过顺序，或保存的顺序与默认一致）。
  var isDefaultSourceOrder: Bool {
    let shown = availableSources.map(\.id)
    let shownIDs = Set(shown)
    let natural = (DiscoverSource.allCases + extraSourceSnapshot.map(DiscoverSource.custom))
      .map(\.id)
      .filter { shownIDs.contains($0) }
    return shown == natural
  }

  func reloadLocalConfig() {
    loadLocalConfig()
    applySources()
  }

  /// 换一次来源编辑会话：页面的 task(id:) 会取消旧请求并重新拉目录。
  func restartEditingSession() {
    editingSessionID += 1
    sourceCatalogState = .idle
  }

  /// 当前选中的插件是否仍出现在最近一次成功目录里。
  private var isSelectedPluginInCatalog: Bool {
    guard case .custom(let descriptor) = selectedSource else { return true }
    return extraSourceSnapshot.contains { $0.mediaid_prefix == descriptor.mediaid_prefix }
  }

  /// 保存新默认后，下次进入探索页应用一次；普通 Tab 切换不打断会话内筛选。
  /// 须在 refreshSources/applySources 之后调用，用最新来源列表解析。
  /// - Parameter catalogLoaded: 本次是否成功取得插件目录。目录失败时只应用内置默认：
  ///   内置来源、类型和筛选可以只靠本地配置解析；插件默认依赖最新描述，保留 pending 等下次成功再应用。
  func consumePendingDefaultIfNeeded(catalogLoaded: Bool = true) {
    guard sourcePolicy == .browse, let pending = Self.pendingDefault() else { return }
    guard catalogLoaded || pending.selectedSource.descriptor == nil else { return }
    // 来源被隐藏或已从目录移除时不能应用；保留 pending，避免默认被静默丢弃。
    guard availableSources.contains(where: { $0.id == pending.selectedSource.id }) else { return }
    restoreConfiguration(pending)
    // 只有默认真的落在当前来源上才算应用；被回退/覆盖时保留标记，等可见后重试。
    if selectedSource.id == pending.selectedSource.id {
      Self.clearPendingDefault()
      pluginConfigurationAwaitingCatalog = nil
    }
  }

  func setPluginFilter(_ field: String, value: JSONValue) {
    guard let source = selectedSource.descriptor else { return }
    pluginFilterValues = Self.applyingPluginFilter(
      field: field,
      value: value,
      to: pluginFilterValues,
      defaults: source.filter_params,
      depends: source.depends
    )
  }

  nonisolated static func applyingPluginFilter(
    field: String,
    value: JSONValue,
    to values: [String: JSONValue],
    defaults: [String: JSONValue] = [:],
    depends: [String: [String]]?
  ) -> [String: JSONValue] {
    var result = values
    let oldValue = result[field]
    let defaultValue = defaults[field]
    let normalizedValue =
      !value.isTruthy && defaultValue?.isTruthy == true
      ? defaultValue ?? value
      : value
    result[field] = normalizedValue
    guard oldValue != normalizedValue, let depends else { return result }
    for (dependentField, prerequisites) in depends
    where dependentField != field && prerequisites.contains(field) {
      result[dependentField] = .null
    }
    return result
  }

  func refreshSources() async {
    loadLocalConfig()
    // 先按最新显隐/权限重建可用来源：内置默认能否应用必须用这份新列表判断，
    // 不能沿用上一次 applySources 留下的旧列表。
    applySources()
    // 内置默认不依赖插件目录：先应用一次，慢目录就不会把已保存的来源/类型/筛选拖到回包之后。
    consumePendingDefaultIfNeeded(catalogLoaded: false)
    // 只记录本次激活里用户真实改过几次：目录同步（改名/合同刷新）不算，来回切换来源算。
    let userEditCountAtStart = userEditCount

    guard apiService.canAccess(.discovery) else { return }
    sourceCatalogState = .loading
    do {
      let sources = try await apiService.fetchDiscoverSources()
      // 页面已离开（.task 取消）时旧回包不得应用；同一会话的重复刷新由页面任务自行取消。
      guard !Task.isCancelled else { return }
      extraSourceSnapshot = Self.updatedExtraSourceSnapshot(
        previous: extraSourceSnapshot,
        response: sources
      )
      hasCompletedFirstSourceLoad = true
      applySources()
      sourceCatalogState = .loaded
      // 用户等待期间改过配置就不覆盖本次浏览；插件默认留给下次进入。
      if userEditCount == userEditCountAtStart {
        consumePendingDefaultIfNeeded(catalogLoaded: true)
      }
      restorePluginConfigurationIfNeeded()
    } catch {
      guard !Task.isCancelled else { return }
      Logger.error("动态发现来源加载失败: \(error)")
      extraSourceSnapshot = Self.updatedExtraSourceSnapshot(
        previous: extraSourceSnapshot,
        response: nil
      )
      applySources()
      sourceCatalogState = .failed
      fallBackFromUnconfirmedPluginIfNeeded()
    }
  }

  /// 冷启动时插件目录没加载成功：不要停在未确认的插件上持续请求旧接口，回退到内置来源。
  private func fallBackFromUnconfirmedPluginIfNeeded() {
    // 只影响真正取数的探索页；其他策略保持当前选择。
    guard sourcePolicy == .browse, !hasCompletedFirstSourceLoad,
      selectedSource.descriptor != nil, !isSelectedPluginInCatalog,
      let fallback = availableSources.first(where: { $0.descriptor == nil })
    else { return }
    pluginConfigurationAwaitingCatalog = (configuration, userEditCount)
    applyingProgrammatically {
      let previousSource = selectedSource
      selectedSource = fallback
      onSourceChanged(from: previousSource)
    }
  }

  /// 目录恢复且用户没改过筛选时，把冷启动回退前的插件默认还原回来。
  private func restorePluginConfigurationIfNeeded() {
    guard sourcePolicy == .browse, let awaiting = pluginConfigurationAwaitingCatalog else { return }
    guard userEditCount == awaiting.userEditCount else {
      pluginConfigurationAwaitingCatalog = nil
      return
    }
    guard availableSources.contains(where: { $0.id == awaiting.configuration.selectedSource.id }) else {
      return
    }
    pluginConfigurationAwaitingCatalog = nil
    restoreConfiguration(awaiting.configuration)
  }

  nonisolated static func updatedExtraSourceSnapshot(
    previous: [DiscoverSourceDescriptor],
    response sources: [DiscoverSourceDescriptor]?
  ) -> [DiscoverSourceDescriptor] {
    guard let sources else { return previous }
    var prefixes = Set(["themoviedb", "douban", "bangumi", "anilist"])
    return sources.filter {
      !$0.mediaid_prefix.isEmpty && prefixes.insert($0.mediaid_prefix).inserted
    }
  }

  private func applySources() {
    applyingProgrammatically { applySourcesResolvingDescriptors() }
  }

  /// 重建可用来源并解析最新描述；属于程序化写入，不计入用户编辑。
  private func applySourcesResolvingDescriptors() {
    guard apiService.canAccess(.discovery) else {
      availableSources = []
      if loadsResults { teardownPaginator() }
      return
    }
    var sources = DiscoverSource.allCases.filter {
      $0 != .subscriptionShare || apiService.canAccess(.subscribe)
    }
    sources.append(contentsOf: extraSourceSnapshot.map(DiscoverSource.custom))

    if sourcePolicy != .topShelf {
      let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
      sources = ContentOrdering.orderedVisibleIDs(stored: sourceOrder, current: sources.map(\.id))
        .compactMap { byID[$0] }
    }
    if sourcePolicy == .browse {
      sources = sources.filter { sourceVisibility[$0.id] != false }
    }

    if !loadsResults {
      if let latest = sources.first(where: { $0.id == selectedSource.id }) {
        applyDescriptor(of: latest)
      } else {
        // 目录里已经没有这个来源：保留旧描述供 Top Shelf 草稿继续展示和编辑。
        sources.insert(selectedSource, at: 0)
      }
      availableSources = sources
      return
    }

    availableSources = sources
    reconcileBrowseSelection()
  }

  /// 用目录里的最新来源描述替换当前来源，保留已保存的插件筛选值。
  private func applyDescriptor(of latest: DiscoverSource) {
    selectedSource = latest
    guard let descriptor = latest.descriptor else { return }
    pluginFilterValues = descriptor.filter_params.merging(pluginFilterValues) { _, saved in saved }
    pluginFilterControls = PluginFilterControlParser.parse(descriptor.filter_ui)
  }

  private func reconcileBrowseSelection() {
    let previousSource = selectedSource
    if let latest = availableSources.first(where: { $0.id == previousSource.id }) {
      if latest != previousSource {
        // 用最新描述解析；onSourceChanged 按 Web 合同语义处理筛选值：
        // filter_params 合同不变则保留保存值，合同变化则重置为新默认（废弃字段不再发送）。
        selectedSource = latest
        onSourceChanged(from: previousSource)
      }
    } else if case .custom = previousSource, !hasCompletedFirstSourceLoad,
      sourceVisibility[previousSource.id] != false
    {
      // 首次来源加载完成前保留持久化的插件默认来源，不做回退；已隐藏的除外。
      availableSources.insert(previousSource, at: 0)
    } else if let fallback = availableSources.first {
      selectedSource = fallback
      onSourceChanged(from: previousSource)
    } else {
      teardownPaginator()
      return
    }
    // 全隐藏后重新启用、或冷启动等目录确认后才允许取数：配置没变时去重键不会触发，显式重建。
    if paginator == nil, isSelectedPluginInCatalog {
      setupPaginator(for: buildApiPath())
      lastPaginatorReloadKey = "\(selectedSource.id)\u{0}\(buildApiPath())"
    }
  }

  private func teardownPaginator() {
    paginator?.cancel()
    paginatorCancellable?.cancel()
    paginator = nil
    lastPaginatorReloadKey = nil
  }
}
