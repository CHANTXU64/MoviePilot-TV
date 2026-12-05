import Foundation

/// 按片名认作品时共用的比对规则：TMDB 名称识别、豆瓣条目识别和跳转后的年份核对都用这一份。
///
/// - 片名先全角转半角、去标点和空白、统一大小写；数字之间的小数点保留，
///   「99.9」不会变成「999」或和「9.9」「99」混在一起；各种间隔点（`·`、`・` 等）一并去掉。
/// - 季号后缀「第N季 / Season N / SN」单独解析出来；豆瓣「片名2」这种分季命名在比对候选时按已知片名加季号识别。
nonisolated enum MediaTitleMatching {
  // MARK: - 片名归一化

  /// 去掉的标点：上游 `remove_punctuation` 的那一组，加上各种间隔点、书名号、引号和省略号。
  /// 先做全角转半角，所以这里只列半角形式和没有半角对应的符号。
  private static let punctuation: Set<Character> = [
    "、", ".", "。", ",", ":", ";", "!", "?", "'", "\"", "‘", "’", "“", "”",
    "(", ")", "[", "]", "{", "}", "【", "】", "「", "」", "『", "』", "《", "》", "〈", "〉",
    "-", "‐", "‑", "–", "—", "―", "+", "|", "\\", "_", "/", "&", "#", "~", "～", "〜", "*",
    "·", "・", "･", "•", "‧", "∙", "⋅", "…", "⋯",
  ]
  private static let zeroWidth: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}"]

  /// 比较用的片名；去完之后什么都不剩时为 nil。
  static func normalized(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let characters = Array(halfWidth(raw).lowercased())
    var result = ""
    for (index, character) in characters.enumerated() {
      if character.isWhitespace || zeroWidth.contains(character) { continue }
      if punctuation.contains(character) {
        // 数字之间的小数点是片名的一部分：「99.9」和「999」「99」是不同的作品。
        if character == ".", index > 0, index + 1 < characters.count,
          isASCIIDigit(characters[index - 1]), isASCIIDigit(characters[index + 1])
        {
          result.append(character)
        }
        continue
      }
      result.append(character)
    }
    return result.isEmpty ? nil : result
  }

  /// 全角 ASCII（U+FF01–U+FF5E）和全角空格换成半角，其他字符不动（片假名等不做半角化）。
  private static func halfWidth(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0xFF01...0xFF5E:
        scalars.append(Unicode.Scalar(scalar.value - 0xFEE0) ?? scalar)
      case 0x3000:
        scalars.append(" ")
      default:
        scalars.append(scalar)
      }
    }
    return String(scalars)
  }

  private static func isASCIIDigit(_ character: Character) -> Bool {
    character.isASCII && character.isNumber
  }

  // MARK: - 季号后缀

  /// 一个片名拆成「基础片名（已归一化）+ 后缀里写明的季号」。
  struct TitleForm: Equatable, Sendable {
    let base: String
    /// 片名后缀写明的季号；没有后缀时为 nil。
    let season: Int?
  }

  /// 季号后缀的正则只编译一次：识别时每个候选的每个名字都要拆一遍。
  private static let seasonSuffixRegexes: [NSRegularExpression] = [
    #"[\s:：\-－–—]*第\s*([一二三四五六七八九十百零两\d０-９]+)\s*季$"#,
    #"\s+season\s*(\d+)$"#,
    #"\s+s(\d{1,2})$"#,
  ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

  /// 拆出季号后缀。英文的「Season N」「SN」前面必须有空格，避免把「Mass2」这类片名尾巴当成季号。
  static func form(_ raw: String?) -> TitleForm? {
    guard let raw else { return nil }
    let split = splitSeasonSuffix(halfWidth(raw))
    guard let base = normalized(split.title) else { return nil }
    return TitleForm(base: base, season: split.season)
  }

  /// 去掉季号后缀后的原文（不做归一化），用来拼搜索词；整个片名都是季号时为空串。
  static func removingSeasonSuffix(_ raw: String) -> String {
    splitSeasonSuffix(raw).title
  }

  private static func splitSeasonSuffix(_ raw: String) -> (title: String, season: Int?) {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for regex in seasonSuffixRegexes {
      guard let match = regex.firstMatch(
          in: text, range: NSRange(text.startIndex..., in: text)),
        let numberRange = Range(match.range(at: 1), in: text),
        let wholeRange = Range(match.range, in: text),
        let number = seasonNumber(halfWidth(String(text[numberRange])))
      else { continue }
      text.removeSubrange(wholeRange)
      return (text.trimmingCharacters(in: .whitespacesAndNewlines), number)
    }
    return (text, nil)
  }

  /// 豆瓣「片名2」式分季命名去掉尾部季号后的原文：尾部是 2 以上的一到两位数字、前面不是数字或小数点时才拆，
  /// 「请回答1988」「1917」「86」「99.9」都不拆。拆不出时为 nil。
  static func removingSeasonNumberSuffix(_ raw: String) -> String? {
    splitSeasonNumberSuffix(raw)?.title
  }

  /// 来源条目是第几季：卡片自带的季号优先，其次片名后缀写明的；电视剧再认「片名2」式分季。
  static func sourceSeason(title: String?, season: Int?, isTV: Bool) -> Int? {
    if let season, season >= 0 { return season }
    guard let title else { return nil }
    if let suffixed = form(title)?.season { return suffixed }
    return isTV ? splitSeasonNumberSuffix(title)?.season : nil
  }

  private static func splitSeasonNumberSuffix(_ raw: String) -> (title: String, season: Int)? {
    let characters = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    var digitCount = 0
    while digitCount < characters.count, isASCIIDigit(characters[characters.count - 1 - digitCount]) {
      digitCount += 1
    }
    guard (1...2).contains(digitCount), digitCount < characters.count,
      let number = Int(String(characters.suffix(digitCount))), number >= 2
    else { return nil }
    let prefix = characters.dropLast(digitCount)
    guard let last = prefix.last, last != ".", last != "．" else { return nil }
    let title = String(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized(title) == nil ? nil : (title, number)
  }

  /// 若干片名（片名、原名、别名）的基础片名集合，去掉了季号后缀。
  static func bases(_ raws: [String?]) -> Set<String> {
    Set(raws.compactMap { form($0)?.base })
  }

  /// 季号：阿拉伯数字或中文数字（一到九十九）。
  static func seasonNumber(_ text: String) -> Int? {
    if let value = Int(text) { return value }
    let digits: [Character: Int] = [
      "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
    ]
    let characters = Array(text)
    if characters.count == 1 {
      if characters[0] == "十" { return 10 }
      return digits[characters[0]]
    }
    guard let tenIndex = characters.firstIndex(of: "十"), characters.count <= 3 else { return nil }
    let tens = tenIndex == 0 ? 1 : (characters.count >= 2 ? digits[characters[0]] : nil)
    guard let tens, tenIndex <= 1 else { return nil }
    let rest = characters.suffix(from: tenIndex + 1)
    if rest.isEmpty { return tens * 10 }
    guard rest.count == 1, let ones = digits[rest.first!] else { return nil }
    return tens * 10 + ones
  }

  /// 豆瓣候选片名对上已知片名时给出的季号。
  ///
  /// - 基础片名和已知片名相同：季号取后缀写明的（没写为 nil）。
  /// - 豆瓣「片名2」式分季：已知片名后面直接跟 2 以上的一到两位数字，按这个数字算季号。
  ///   只在要找第 2 季以后（`allowsNumberedSeason`）且已知片名本身已经对上时才这样拆：
  ///   电影续集（「战狼2」）和「请回答1988」「1917」这类片名不受影响。
  /// - 对不上时为 nil。
  static func matchedSeason(
    of candidate: String?, knownBases: Set<String>, allowsNumberedSeason: Bool
  ) -> SeasonMatch? {
    guard let form = form(candidate) else { return nil }
    if knownBases.contains(form.base) { return SeasonMatch(season: form.season) }
    guard allowsNumberedSeason, form.season == nil else { return nil }
    for base in knownBases where form.base.count > base.count && form.base.hasPrefix(base) {
      let rest = form.base.dropFirst(base.count)
      guard (1...2).contains(rest.count), rest.allSatisfy(isASCIIDigit),
        let number = Int(rest), number >= 2
      else { continue }
      return SeasonMatch(season: number)
    }
    return nil
  }

  struct SeasonMatch: Equatable, Sendable {
    /// 候选条目所属的季；片名没写季号时为 nil（豆瓣按惯例是第一季或整部）。
    let season: Int?

    /// 候选条目能不能当作要找的那一季：不分季的请求都可以；
    /// 要第 1 季时接受没写季号或写明第 1 季的；第 2 季起必须写明同一季。
    func fits(_ wanted: Int?) -> Bool {
      guard let wanted else { return true }
      if let season { return season == wanted }
      return wanted == 1
    }
  }

  // MARK: - 年份

  /// 允许的年份误差：首播与上映、制作与发行常差一年。
  static let yearTolerance = 1

  /// 开头四位是合理年份时取出来（「2016」「2016-04-17」都可以）。
  static func year(_ raw: String?) -> Int? {
    guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), raw.count >= 4,
      let value = Int(raw.prefix(4)), (1870...2200).contains(value)
    else { return nil }
    return value
  }

  enum YearEvidence: Equatable, Sendable {
    case match
    case mismatch
    /// 任何一方没有年份：不能下结论。
    case unknown
  }

  /// 来源年份和目标的任意一个年份（整剧首播、各季首播或上映年）相差不超过一年就算对上。
  static func yearEvidence(originYear: Int?, targetYears: [Int]) -> YearEvidence {
    guard let originYear, !targetYears.isEmpty else { return .unknown }
    return targetYears.contains { abs($0 - originYear) <= yearTolerance } ? .match : .mismatch
  }

  /// TMDB 详情能拿来核对的年份：首播或上映年，剧集再加上每一季的首播年（特别篇不算）。
  static func targetYears(of detail: MediaInfo) -> [Int] {
    var years = [year(detail.year), year(detail.release_date)].compactMap { $0 }
    for season in detail.season_info ?? [] {
      guard let number = season.season_number, number >= 1, let value = year(season.air_date)
      else { continue }
      years.append(value)
    }
    return years
  }

  /// 识别当场就能排除的候选：剧比来源这一季开播还晚一年以上（这一季播出时这部剧还不存在），
  /// 电影上映年差一年以上。候选只有整剧首播年，看不到各季年份，更早开播的剧要等到详情页再核对；
  /// 但来源明确是第 1 季时，它的年份就是首播年，早一年以上的同名剧只会是另一部（比如翻拍前的旧版）。
  static func isImpossibleCandidate(
    originYear: Int?, candidateYear: Int?, isTV: Bool, isFirstSeason: Bool = false
  ) -> Bool {
    guard let originYear, let candidateYear else { return false }
    if isTV, !isFirstSeason { return candidateYear > originYear + yearTolerance }
    return abs(candidateYear - originYear) > yearTolerance
  }

  /// 媒体类型统一成 `movie` / `tv`；认不出时为 nil。
  static func mediaKind(_ raw: String?) -> String? {
    switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "电影", "movie": "movie"
    case "电视剧", "剧集", "tv": "tv"
    default: nil
    }
  }
}

/// 一个 TMDB 条目：类型加编号（电影和剧集的编号各自独立，同一个数字可能是两部作品）。
nonisolated struct TMDBRef: Hashable, Codable, Sendable {
  /// `movie` / `tv`
  let type: String
  let id: Int
}

/// 名称识别的来源：反向缓存按它记「这个来源已经证实不是哪些 TMDB 条目」。
///
/// 有非 TMDB 的来源身份（豆瓣、Bangumi、AniList、插件）时按身份记；
/// 媒体库条目等没有来源身份的，按归一化片名、年份和类型记——同样的输入总会识别出同样的结果。
nonisolated struct MediaRecognitionOrigin: Hashable, Sendable {
  let key: String

  init?(identity: MediaIdentity?, title: String?, year: String?, type: String?) {
    if let identity, let source = MediaIdentifier.normalizeSource(identity.source),
      source != "themoviedb", let mediaID = MediaIdentifier.normalizedString(identity.mediaId)
    {
      key = "id|\(source)|\(mediaID)"
      return
    }
    guard let title = MediaTitleMatching.normalized(title) else { return nil }
    let year = MediaTitleMatching.year(year).map(String.init) ?? ""
    let kind = MediaTitleMatching.mediaKind(type) ?? ""
    key = "title|\(kind)|\(year)|\(title)"
  }

  init?(media: MediaInfo) {
    self.init(identity: media.identity, title: media.title, year: media.year, type: media.type)
  }
}

/// 名称识别跳到 TMDB 详情时带过去的核对信息（只在本机导航时携带，不编码、不参与身份比较）。
/// 详情加载完后按年份核对：明显不是同一部的，记进反向缓存，这个来源以后不再跳到它。
nonisolated struct NameRecognitionCheck: Hashable, Sendable {
  let origin: MediaRecognitionOrigin
  /// 来源条目的年份（豆瓣分季条目是这一季的年份）。
  let originYear: Int
  /// 来源条目是第几季（剧集）；没有季号时按第 1 季核对。
  let originSeason: Int?
  let target: TMDBRef

  /// 来源有年份、目标类型明确时才带；否则详情页没法核对。
  init?(
    origin: MediaRecognitionOrigin?, originYear: String?, originSeason: Int? = nil, tmdbID: Int,
    tmdbType: String?
  ) {
    guard let origin, let year = MediaTitleMatching.year(originYear),
      let kind = MediaTitleMatching.mediaKind(tmdbType)
    else { return nil }
    self.origin = origin
    self.originYear = year
    self.originSeason = originSeason
    self.target = TMDBRef(type: kind, id: tmdbID)
  }

  /// 完整详情是这次跳转的目标、年份又明显对不上时为 true；数据不全时不下结论。
  ///
  /// 剧集只要任意一季对上就算（豆瓣和 TMDB 的季号常常对不上，不只看同号的那一季）。对不上时：
  /// - TMDB 有来源这一季、但没写日期：这一季哪年播的不知道，不下结论。
  /// - 季列表比声明的常规季数少：缺的那些季哪年播的不知道，季号又可能错位（真正对应的正好是缺的那季），不下结论。
  /// - 来源年份比所有已知年份都晚：可能是 TMDB 还没收录的新一季，TMDB 已经有这一季时才算对不上。
  func isContradicted(by detail: MediaInfo) -> Bool {
    guard MediaIdentifier.validNumericIdentifier(detail.tmdb_id) == target.id,
      MediaTitleMatching.mediaKind(detail.type) == target.type
    else { return false }
    let years = MediaTitleMatching.targetYears(of: detail)
    guard MediaTitleMatching.yearEvidence(originYear: originYear, targetYears: years) == .mismatch
    else { return false }
    guard target.type == "tv" else { return true }
    let season = originSeason ?? 1
    let entry = detail.season_info?.first { $0.season_number == season }
    if let entry, MediaTitleMatching.year(entry.air_date) == nil { return false }
    if let expected = detail.reportedSeasonCount,
      Set((detail.season_info ?? []).compactMap(\.season_number).filter { $0 > 0 }).count < expected
    {
      return false
    }
    if let latest = years.max(), originYear > latest + MediaTitleMatching.yearTolerance {
      return entry != nil
    }
    return true
  }
}
