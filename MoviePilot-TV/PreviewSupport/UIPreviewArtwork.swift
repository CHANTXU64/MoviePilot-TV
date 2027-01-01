#if DEBUG
  import UIKit

  /// 现画的海报、背景、剧照和头像，画法在 `UIPreviewPainter`。地址里带片子编号，海报带片名，便于看出图有没有配错。
  nonisolated enum UIPreviewArtwork {
    enum Kind: String { case poster, backdrop, still, person, library, avatar }

    static func url(_ kind: Kind, _ id: String) -> String {
      "https://image.tmdb.org/t/p/original/\(kind.rawValue)-\(id).jpg"
    }

    static func reply(to request: UIPreviewRequest) -> UIPreviewReply? {
      // MoviePilot 图片代理把原地址放在 `imgurl` 里。
      let target = request.query["imgurl"].flatMap(URL.init(string:)) ?? request.url
      guard let (kind, id) = parse(target.path(percentEncoded: false)) else { return nil }
      return .data(draw(kind, id: id), type: "image/jpeg", status: 200)
    }

    private static func parse(_ path: String) -> (Kind, String)? {
      if let match = path.firstMatch(of: /\/(poster|backdrop|still|person|library|avatar)-([\w-]+)\.(?:jpg|png)$/) {
        return Kind(rawValue: String(match.1)).map { ($0, String(match.2)) }
      }
      // Emby：剧照用单集编号，其余按片子编号。
      if let match = path.firstMatch(of: /\/Items\/([\w-]+)\/Images\/(\w+)/) {
        let id = String(match.1)
        if match.2 == "Chapter" { return (.still, id.trimmingCharacters(in: .letters) + "-" + (path.split(separator: "/").last ?? "0")) }
        if id.hasPrefix("e") { return (.still, String(id.dropFirst())) }
        if id.hasPrefix("v") { return (.still, id) }
        let number = id.hasPrefix("s") ? String(id.dropFirst()) : id
        return (match.2 == "Primary" ? .poster : .backdrop, number)
      }
      return nil
    }

    /// 画过的图留着，同一张不重复画。`NSCache` 自己加锁。
    private nonisolated(unsafe) static let drawn = NSCache<NSString, NSData>()

    private static func draw(_ kind: Kind, id: String) -> Data {
      let key = "\(kind.rawValue)-\(id)" as NSString
      if let data = drawn.object(forKey: key) { return data as Data }
      let data = UIImage(cgImage: picture(kind, id: id)).jpegData(compressionQuality: 0.85)!
      drawn.setObject(data as NSData, forKey: key)
      return data
    }

    private static func picture(_ kind: Kind, id: String) -> CGImage {
      let size =
        switch kind {
        case .poster: CGSize(width: 500, height: 750)
        case .backdrop: CGSize(width: 1920, height: 1080)
        case .still, .library: CGSize(width: 960, height: 540)
        case .person: CGSize(width: 450, height: 675)
        case .avatar: CGSize(width: 300, height: 300)
        }
      if kind == .library, let (name, titles) = libraries[id] {
        var painter = UIPreviewPainter(size: size, titleID: titles[0], seed: titles[0])
        painter.drawLibraryCover(name, posters: titles.map { picture(.poster, id: "\($0)") })
        return painter.image
      }
      let numbers = id.split(separator: "-").compactMap { Int($0) }
      let title = numbers.first.flatMap(UIPreviewLibrary.title)
      let seed = numbers.first ?? id.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) }
      // 分集剧照、章节图和同一部片的其他图换个取景。
      var painter = UIPreviewPainter(size: size, titleID: title?.id, seed: seed, variant: numbers.dropFirst().reduce(0) { $0 &* 131 &+ $1 })
      guard kind != .person, kind != .avatar else {
        let isKnown = kind == .avatar ? seed <= 5 : UIPreviewLibrary.people.contains { $0.id == seed }
        painter.drawPortrait(isWoman: isKnown ? UIPreviewLibrary.women.contains(seed) : nil)
        return painter.image
      }
      painter.drawScene()
      // 横图和真实背景一样不带字。
      if kind == .poster, let title { painter.drawPosterTitle(title.title, original: title.original) }
      return painter.image
    }

    private static let libraries: [String: (name: String, titles: [Int])] = [
      "movies": ("电影", [693134, 842675, 872585]), "shows": ("剧集", [95396, 126308, 204541]),
      "anime": ("动画", [209867, 94605, 37854]), "films": ("纪录片", [1_226_578, 438631, 842675]),
      "music": ("演唱会", [10997, 545611, 976573]), "family": ("家庭录像", [129, 209867, 1_226_578]),
    ]
  }
#endif
