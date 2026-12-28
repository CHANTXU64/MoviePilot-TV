import Foundation

/// 按预期媒体类型读取根节点的直接子字段。跳过演职员、合集、关联影片及播放地址。
nonisolated struct LocalNFO: Equatable, Sendable {
  enum Kind: String, Sendable { case movie, series = "tvshow", episode = "episodedetails" }
  static let limit = 512 * 1024
  var ids = [String: String]()
  var names = Set<String>()
  var year: String?
  var season: Int?
  var episode: Int?
  var aired: String?

  static func parse(_ bytes: Data, kind: Kind = .movie) -> Self? {
    guard !bytes.isEmpty, bytes.count <= limit, !bytes.contains(0),
      let xml = String(data: bytes, encoding: .utf8), !xml.localizedCaseInsensitiveContains("<!DOCTYPE"),
      !xml.localizedCaseInsensitiveContains("<!ENTITY") else { return nil }
    let parser = XMLParser(data: bytes)
    let reader = Reader(kind)
    parser.delegate = reader
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    guard parser.parse(), parser.parserError == nil, reader.depth == 0, reader.foundRoot else { return nil }
    return reader.result
  }

  @concurrent static func decode(_ bytes: Data, kind: Kind = .movie) async -> Self? { parse(bytes, kind: kind) }

  private final class Reader: NSObject, XMLParserDelegate {
    var result = LocalNFO()
    var depth = 0
    let kind: Kind
    init(_ kind: Kind) { self.kind = kind }
    var foundRoot = false
    private var field: String?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
      qualifiedName qName: String?, attributes: [String: String]) {
      depth += 1
      let name = elementName.lowercased()
      if depth == 1 {
        guard name == kind.rawValue, !foundRoot else { parser.abortParsing(); return }
        foundRoot = true
      } else if depth == 2 {
        text = ""
        switch name {
        case "season", "episode", "aired": field = kind == .episode ? name : nil
        case "title", "originaltitle", "year", "id": field = kind != .episode ? name : nil
        case "uniqueid":
          let source = ExternalMediaID.normalizedSource(attributes["type"]?.nilIfBlank ?? "")
          field = ["tmdb", "imdb", "tvdb", "douban"].contains(source) ? source : nil
        case "tmdbid", "imdbid", "tvdbid", "doubanid": field = String(name.dropLast(2))
        default: field = nil
        }
      } else if depth > 48 || field != nil { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      guard field != nil else { return }
      text += string
      if text.utf8.count > 2048 { parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
      if let value = String(data: CDATABlock, encoding: .utf8) { self.parser(parser, foundCharacters: value) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
      defer {
        if depth == 2 { field = nil }
        depth -= 1
      }
      guard depth == 2, var key = field, let value = text.nilIfBlank else { return }
      switch key {
      case "title", "originaltitle": result.names.insert(value)
      case "season", "episode":
        guard let number = Int(value), number >= 0 else { parser.abortParsing(); return }
        if key == "season" {
          guard result.season == nil else { parser.abortParsing(); return }
          result.season = number
        } else {
          guard result.episode == nil else { parser.abortParsing(); return }
          result.episode = number
        }
      case "aired": result.aired = value
      case "year":
        guard value.wholeMatch(of: /[0-9]{4}/) != nil, value != "0000" else { return }
        guard result.year == nil || result.year == value
        else { parser.abortParsing(); return }
        result.year = value
      default:
        if key == "id" {
          guard value.lowercased().hasPrefix("tt") else { return }
          key = "imdb"
        }
        guard let id = ExternalMediaID.valid(value.lowercased(), source: key),
          key != "imdb" || id.wholeMatch(of: /tt[0-9]+/) != nil,
          result.ids[key] == nil || result.ids[key] == id else { parser.abortParsing(); return }
        result.ids[key] = id
      }
    }
  }
}
