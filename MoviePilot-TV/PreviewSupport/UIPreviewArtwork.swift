#if DEBUG
  import UIKit

  /// 现画的海报、背景、剧照和头像。地址里带片子编号，同一部片每次画出来都一样；带片名，便于看出图有没有配错。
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
        if match.2 == "Chapter" { return (.still, id + "-" + (path.split(separator: "/").last ?? "0")) }
        if id.hasPrefix("e") { return (.still, String(id.dropFirst())) }
        let number = id.hasPrefix("s") ? String(id.dropFirst()) : id
        return (match.2 == "Primary" ? .poster : .backdrop, number)
      }
      return nil
    }

    private static func draw(_ kind: Kind, id: String) -> Data {
      let size =
        switch kind {
        case .poster: CGSize(width: 500, height: 750)
        case .backdrop: CGSize(width: 1920, height: 1080)
        case .still, .library: CGSize(width: 960, height: 540)
        case .person: CGSize(width: 450, height: 675)
        case .avatar: CGSize(width: 300, height: 300)
        }
      let numbers = id.split(separator: "-").compactMap { Int($0) }
      let title = numbers.first.flatMap(UIPreviewLibrary.title)
      let seed = numbers.reduce(id.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) }) { $0 &* 131 &+ $1 }
      let hue = CGFloat(abs(seed) % 360) / 360
      // 《千与千寻》用浅色画面，看浅底上的文字是否还读得清。
      let isBright = title?.id == 129
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.opaque = true
      return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.8) { renderer in
        let context = renderer.cgContext
        func color(_ shift: CGFloat, _ saturation: CGFloat, _ brightness: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
          UIColor(
            hue: (hue + shift).truncatingRemainder(dividingBy: 1), saturation: isBright ? saturation * 0.35 : saturation,
            brightness: isBright ? 1 - (1 - brightness) * 0.35 : brightness, alpha: alpha
          ).cgColor
        }
        let sky = CGGradient(
          colorsSpace: CGColorSpaceCreateDeviceRGB(),
          colors: [color(0, 0.75, 0.22), color(0.05, 0.6, 0.5), color(0.12, 0.45, 0.85)] as CFArray,
          locations: [0, 0.55, 1])!
        context.drawLinearGradient(sky, start: .zero, end: CGPoint(x: size.width * 0.3, y: size.height),
          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        if kind == .person || kind == .avatar {
          drawFigure(in: size, context: context, fill: color(0.5, 0.25, 0.92, 0.9))
          return
        }
        drawLandscape(in: size, seed: abs(seed), context: context) { color(0.02, 0.7, $0) }
        // 横图和真实背景一样不带字。海报和媒体库封面的字放在中间，让开 App 画在四角的图标。
        guard kind == .poster || kind == .library else { return }
        let text = kind == .library ? (["movies": "电影", "shows": "剧集", "anime": "动画", "films": "纪录片", "music": "演唱会"][id] ?? id) : title?.title ?? id
        let label = NSAttributedString(
          string: text,
          attributes: [
            .font: UIFont.systemFont(ofSize: size.width * (text.count > 8 ? 0.09 : 0.14), weight: .heavy),
            .foregroundColor: UIColor(white: isBright ? 0.15 : 1, alpha: 0.95),
          ])
        let inset = size.width * 0.08
        let box = label.boundingRect(
          with: CGSize(width: size.width - inset * 2, height: size.height), options: .usesLineFragmentOrigin, context: nil)
        label.draw(
          with: CGRect(x: inset, y: (size.height - box.height) / 2, width: size.width - inset * 2, height: box.height),
          options: .usesLineFragmentOrigin, context: nil)
      }
    }

    private static func drawLandscape(
      in size: CGSize, seed: Int, context: CGContext, color: (CGFloat) -> CGColor
    ) {
      let radius = size.width * 0.11
      context.setFillColor(UIColor(white: 1, alpha: 0.75).cgColor)
      context.fillEllipse(
        in: CGRect(
          x: size.width * (0.15 + CGFloat(seed % 60) / 100), y: size.height * 0.16, width: radius * 2, height: radius * 2))
      for layer in 0..<3 {
        let base = size.height * (0.52 + CGFloat(layer) * 0.14)
        context.move(to: CGPoint(x: 0, y: size.height))
        for step in 0...12 {
          let phase = CGFloat(step) * 0.9 + CGFloat(seed % 97) * CGFloat(layer + 1) * 0.37
          context.addLine(
            to: CGPoint(x: size.width * CGFloat(step) / 12, y: base + sin(phase) * size.height * 0.07))
        }
        context.addLine(to: CGPoint(x: size.width, y: size.height))
        context.closePath()
        context.setFillColor(color(0.36 - CGFloat(layer) * 0.11))
        context.fillPath()
      }
    }

    private static func drawFigure(in size: CGSize, context: CGContext, fill: CGColor) {
      context.setFillColor(fill)
      let head = size.width * 0.38
      context.fillEllipse(in: CGRect(x: (size.width - head) / 2, y: size.height * 0.24, width: head, height: head * 1.2))
      context.fillEllipse(
        in: CGRect(x: size.width * 0.08, y: size.height * 0.24 + head * 1.35, width: size.width * 0.84, height: size.height))
    }
  }
#endif
