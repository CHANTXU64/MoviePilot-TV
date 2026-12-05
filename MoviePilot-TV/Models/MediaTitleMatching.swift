import Foundation

/// 按片名认作品时共用的比对规则：TMDB 名称识别、豆瓣条目识别和跳转后的年份核对都用这一份。
///
/// - 片名先全角转半角、去标点和空白、统一大小写；数字之间的小数点保留，
///   「99.9」不会变成「999」或和「9.9」「99」混在一起；各种间隔点（`·`、`・` 等）一并去掉。
/// - 季号后缀「第N季 / Season N / SN」单独解析出来；豆瓣「片名2」这种分季命名在比对候选时按已知片名加季号识别。
///
/// 覆盖范围按实际数据定：TMDB 片名与别名、豆瓣条目标题、媒体库标题（可带「(年份)」）的真实写法。
/// 只能靠拼出来的组合或极少见的写法（中文后紧贴「S2」、季号夹在中英文片名中间等）不额外处理：
/// 漏认只会按「未识别」处理，不会跳错；真跳错了由跳转后的年份核对排除。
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
  /// 「请回答1988」「1917」「86」「99.9」都不拆。尾部的罗马数字（「灵能百分百 II」「…Ⅲ」）同样算季号，
  /// 见 `romanSeason`。拆不出时为 nil。
  static func removingSeasonNumberSuffix(_ raw: String) -> String? {
    splitSeasonNumberSuffix(raw)?.title
  }

  /// 来源条目是第几季：卡片自带的季号优先，其次片名后缀写明的；电视剧再认「片名2」式分季。
  /// 先去掉片名里和 `year` 相同的年份（见 `removingYear`），「某剧 第二季 (2018)」才拆得出季号。
  /// `year` 必填：识别和跳转后的核对要按同一个季号，漏传会让核对按错的季比年份。
  static func sourceSeason(title: String?, season: Int?, isTV: Bool, year: String?) -> Int? {
    if let season, season >= 0 { return season }
    guard let raw = title else { return nil }
    let title = removingYear(raw, year: year) ?? raw
    if let suffixed = form(title)?.season { return suffixed }
    return isTV ? splitSeasonNumberSuffix(title)?.season : nil
  }

  /// 去掉片名里写的年份：媒体库标题常带年份（Emby/Plex 的「片名 (2016)」）。
  /// 只去掉和 `year` 相同的四位年份；去完什么都不剩、或没给片名时为 nil。
  static func removingYear(_ raw: String?, year: String?) -> String? {
    guard var text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
    if let year = year?.trimmingCharacters(in: .whitespaces), year.count == 4, text.contains(year) {
      for pattern in ["(\(year))", "[\(year)]", " \(year)", "（\(year)）", "【\(year)】", "　\(year)"] {
        text = text.replacingOccurrences(of: pattern, with: "")
      }
    }
    text = text.trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
  }

  private static func splitSeasonNumberSuffix(_ raw: String) -> (title: String, season: Int)? {
    let characters = Array(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    if let roman = splitRomanSeasonSuffix(characters) { return roman }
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

  /// 尾部罗马数字季号：Unicode 的 Ⅱ–Ⅻ 直接认；ASCII 的要大写、两个字母以上（II、III、IV、VI…XII），
  /// 前面是空格或中日文字符——单个 V、X 不认，「机动新世纪高达X」这类片名不拆。
  private static func splitRomanSeasonSuffix(_ characters: [Character]) -> (title: String, season: Int)? {
    guard let last = characters.last else { return nil }
    var suffixCount = 0
    var season: Int?
    if let value = unicodeRomanValues[last] {
      suffixCount = 1
      season = value
    } else {
      while suffixCount < characters.count, "IVX".contains(characters[characters.count - 1 - suffixCount]) {
        suffixCount += 1
      }
      guard suffixCount < characters.count else { return nil }
      let before = characters[characters.count - 1 - suffixCount]
      guard before.isWhitespace || !before.isASCII else { return nil }
      season = asciiRomanValues[String(characters.suffix(suffixCount))]
    }
    guard let season, season >= 2, suffixCount < characters.count else { return nil }
    let title = String(characters.dropLast(suffixCount)).trimmingCharacters(in: .whitespacesAndNewlines)
    return normalized(title) == nil ? nil : (title, season)
  }

  private static let asciiRomanValues: [String: Int] = [
    "II": 2, "III": 3, "IV": 4, "VI": 6, "VII": 7, "VIII": 8, "IX": 9, "XI": 11, "XII": 12,
  ]
  /// Ⅰ–Ⅻ（U+2160–216B）和小写 ⅰ–ⅻ（U+2170–217B）。
  private static let unicodeRomanValues: [Character: Int] = {
    var values: [Character: Int] = [:]
    for offset in 0..<12 {
      for base in [0x2160, 0x2170] {
        if let scalar = Unicode.Scalar(base + offset) { values[Character(scalar)] = offset + 1 }
      }
    }
    return values
  }()

  /// 归一化片名（已转小写、去掉空格）尾部剩下的那段是不是季号：2 以上的一到两位数字，或罗马数字。
  private static func numberedSeason(_ rest: Substring) -> Int? {
    if (1...2).contains(rest.count), rest.allSatisfy(isASCIIDigit), let number = Int(rest), number >= 2 {
      return number
    }
    if rest.count == 1, let first = rest.first, let value = unicodeRomanValues[first], value >= 2 {
      return value
    }
    return asciiRomanValues[rest.uppercased()]
  }

  /// 候选片名能拆成「已知片名 + 季号」时的季号。已知片名从长到短、同样长按字典序试，结果固定。
  private static func numberedSeason(of base: String, knownBases: Set<String>) -> Int? {
    let prefixes = knownBases.filter { $0.count < base.count && base.hasPrefix($0) }
      .sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    for prefix in prefixes {
      if let season = numberedSeason(base.dropFirst(prefix.count)) { return season }
    }
    return nil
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
  /// - 豆瓣「片名2」式分季：已知片名后面直接跟 2 以上的一到两位数字（或罗马数字），按它算季号；
  ///   候选和某个别名完全相同、又能拆成更短的已知片名加季号时，也按拆出的季号算。
  ///   只在按季找（`allowsNumberedSeason`，第 1 季也算）且已知片名本身已经对上时才这样拆：
  ///   找第 1 季时也要认出「片名2」是第 2 季、把它排除（TMDB 别名里常收录「片名2」）；
  ///   不分季的请求和电影续集（「战狼2」）、「请回答1988」「1917」这类片名不受影响。
  /// - 对不上时为 nil。
  static func matchedSeason(
    of candidate: String?, knownBases: Set<String>, allowsNumberedSeason: Bool
  ) -> SeasonMatch? {
    guard let form = form(candidate) else { return nil }
    // 按季找、候选没写季号时，先看能不能拆成「更短的已知片名 + 季号」：
    // TMDB 别名里常同时收录「胜者即是正义」和「胜者即是正义2」，和后者完全对上也要按第 2 季算
    // ——找第 2 季时用它，找第 1 季时排除它。
    let numbered =
      allowsNumberedSeason && form.season == nil
      ? numberedSeason(of: form.base, knownBases: knownBases) : nil
    if let numbered { return SeasonMatch(season: numbered) }
    if knownBases.contains(form.base) { return SeasonMatch(season: form.season) }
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
/// 键里不含季号：记进来的前提是目标各季的年份都对不上来源，结论针对整部剧，换一季也成立。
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

  /// 按片名、年份和类型记的来源（媒体库条目等没有来源身份的）。
  var isTitleBased: Bool { key.hasPrefix("title|") }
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

  /// `.nameRecognitionRejected` 通知里放核对信息的键；通知的 object 是记下认错的 `APIService`。
  static let notificationUserInfoKey = "nameRecognitionCheck"

  /// 只认 `service` 发的通知（别的会话记下的认错不归这里管）。监听方订阅时不要用
  /// `publisher(for:object:)` 过滤：它会强持有 object，服务 → 预载器/首页 → 订阅 → 服务成环，会话结束后释放不掉。
  init?(rejectionNotification notification: Notification, from service: AnyObject?) {
    guard let service, notification.object as AnyObject? === service,
      let check = notification.userInfo?[Self.notificationUserInfoKey] as? NameRecognitionCheck
    else { return nil }
    self = check
  }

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
  /// 剧集只要任意一季对上就算：豆瓣和 TMDB 的季号常常对不上，只看同号那一季会把对的剧排除 30 天，
  /// 而放过一次错的只是多跳错一次。也不因为某一季没写日期就整体不下结论：TMDB 上已宣布未定档的新季很常见，
  /// 那样同名的错剧就永远排除不掉。对不上时：
  /// - 来源是特别篇（第 0 季）：不下结论。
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
    // 来源是特别篇：上面的年份不算第 0 季，拿它判断会自相矛盾，不下结论。
    if season == 0 { return false }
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
