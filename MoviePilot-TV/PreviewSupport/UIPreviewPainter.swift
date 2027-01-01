#if DEBUG
  import CoreGraphics
  import CoreText
  import Foundation

  /// 现画的画面：每部片有自己的场景和配色，同一个编号每次画出来都一样。只用 Core Graphics，坐标从左上角开始。
  nonisolated struct UIPreviewPainter {
    enum Scene: CaseIterable {
      case dunes, space, blast, clouds, city, foldedCity, sea, forest, mountains, corridor, rings, burst, curtain
    }

    struct Look {
      let scene: Scene
      /// 天空从上到下三种颜色、最近处的颜色、光源的颜色。
      let sky: [UInt32]
      let ink: UInt32
      let glow: UInt32
    }

    private static let looks: [Int: Look] = [
      693134: Look(scene: .dunes, sky: [0x3A1C12, 0xB4541F, 0xF2B45C], ink: 0x2A120B, glow: 0xFFE3AE),
      438631: Look(scene: .dunes, sky: [0x101C2C, 0x3E5A72, 0xC9B79A], ink: 0x0C1622, glow: 0xF6E9CF),
      157336: Look(scene: .space, sky: [0x03060F, 0x0B1A33, 0x1F4468], ink: 0x02040A, glow: 0xFFD9A0),
      872585: Look(scene: .blast, sky: [0x0B0808, 0x43160B, 0xE06A1B], ink: 0x080404, glow: 0xFFE9B0),
      129: Look(scene: .clouds, sky: [0x8CCBE8, 0xC7E8F2, 0xFBF3DC], ink: 0x7FB6C4, glow: 0xFFFFFF),
      496243: Look(scene: .city, sky: [0x17211C, 0x3F5A4A, 0xA9B98E], ink: 0x0C1410, glow: 0xF3E9B4),
      10997: Look(scene: .curtain, sky: [0x3B0508, 0x8E1014, 0x5B070B], ink: 0x1C0204, glow: 0xFFDFA0),
      842675: Look(scene: .space, sky: [0x050A14, 0x11304A, 0x4C8FAE], ink: 0x03070E, glow: 0xBFE8FF),
      545611: Look(scene: .burst, sky: [0x1B0F3A, 0x6A1F6E, 0xE2574C], ink: 0x120924, glow: 0xFFE27A),
      27205: Look(scene: .foldedCity, sky: [0x1B2A38, 0x55738A, 0xBFD0D6], ink: 0x101A24, glow: 0xF7F3E4),
      155: Look(scene: .city, sky: [0x05080F, 0x142238, 0x35587E], ink: 0x03050A, glow: 0xDCEBFF),
      1_011_985: Look(scene: .rings, sky: [0x0B0B0D, 0x2A2A2F, 0x55555C], ink: 0x060607, glow: 0xF4F0E6),
      976573: Look(scene: .burst, sky: [0x0E2E63, 0x2F7FB5, 0xFF8A3C], ink: 0x0A1E40, glow: 0xFFE9A8),
      806704: Look(scene: .city, sky: [0x0A0A0C, 0x3A1214, 0xA8322A], ink: 0x050506, glow: 0xFFD3C2),
      1_226_578: Look(scene: .mountains, sky: [0xE9DFC8, 0xD9C8A2, 0xB98D5A], ink: 0x2F3B36, glow: 0xC8412B),
      95396: Look(scene: .corridor, sky: [0x0F2A2A, 0x3E6B66, 0xCFE3DB], ink: 0x0A1D1D, glow: 0xF4FFFB),
      1396: Look(scene: .dunes, sky: [0x26331A, 0x7E8A2E, 0xE6CF6B], ink: 0x1A1F0E, glow: 0xFFF4B8),
      126308: Look(scene: .sea, sky: [0x101820, 0x4E3A3C, 0xD9774A], ink: 0x0A0F14, glow: 0xFFD0A0),
      204541: Look(scene: .space, sky: [0x12040A, 0x4B0E1E, 0xB5402F], ink: 0x090205, glow: 0xFFC98A),
      209867: Look(scene: .forest, sky: [0x3D6FA8, 0x8FC1DC, 0xF7E8C4], ink: 0x1F4A3C, glow: 0xFFF7DC),
      87108: Look(scene: .blast, sky: [0x0A1210, 0x24423A, 0x9FB86A], ink: 0x060B0A, glow: 0xEFFFC2),
      100088: Look(scene: .forest, sky: [0x152019, 0x46603F, 0xC9C28A], ink: 0x0C140E, glow: 0xF5EFC0),
      94605: Look(scene: .city, sky: [0x16102F, 0x4A2B78, 0xE0689B], ink: 0x0C081C, glow: 0x9FF3F0),
      37854: Look(scene: .sea, sky: [0x1B5FA8, 0x62B4E0, 0xFFF0C2], ink: 0x0E3A66, glow: 0xFFFFFF),
      125988: Look(scene: .rings, sky: [0x14120E, 0x4A3F2C, 0xA98C4E], ink: 0x0A0907, glow: 0xFFE7A6),
      136315: Look(scene: .city, sky: [0x1A2233, 0x7A5A5A, 0xF0A25E], ink: 0x0E131E, glow: 0xFFE2B5),
      119051: Look(scene: .curtain, sky: [0x101014, 0x34323E, 0x1A1920], ink: 0x08080A, glow: 0xD9D4F2),
      220_102: Look(scene: .city, sky: [0x24060F, 0x8C1C2E, 0xF0A03C], ink: 0x140308, glow: 0xFFE38C),
    ]

    let size: CGSize
    let look: Look
    private var random: Random
    private let context: CGContext

    private var width: CGFloat { size.width }
    private var height: CGFloat { size.height }

    /// `variant` 不同时，同一部片换个取景，用在分集剧照上。
    init(size: CGSize, titleID: Int?, seed: Int, variant: Int = 0) {
      self.size = size
      random = Random(state: UInt64(truncatingIfNeeded: seed &* 7919 &+ variant &* 104_729 &+ 17))
      look = titleID.flatMap { Self.looks[$0] } ?? Self.looks.sorted { $0.key < $1.key }[abs(seed) % Self.looks.count].value
      context = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      context.translateBy(x: 0, y: size.height)
      context.scaleBy(x: 1, y: -1)
      guard variant > 0 else { return }
      let zoom = 1.05 + 0.75 * random.next()
      context.translateBy(x: -(zoom - 1) * size.width * random.next(), y: -(zoom - 1) * size.height * random.next())
      context.scaleBy(x: zoom, y: zoom)
    }

    var image: CGImage { context.makeImage()! }

    // MARK: - 场景

    mutating func drawScene() {
      fill(CGRect(origin: .zero, size: size), look.sky.map { Self.color($0) })
      switch look.scene {
      case .dunes: dunes()
      case .space: space()
      case .blast: blast()
      case .clouds: clouds()
      case .city: city(from: 0.42)
      case .foldedCity:
        city(from: 0.52)
        context.saveGState()
        context.translateBy(x: width, y: height)
        context.rotate(by: .pi)
        city(from: 0.68, isGlowing: false)
        context.restoreGState()
      case .sea: sea()
      case .forest: forest()
      case .mountains: mountains()
      case .corridor: corridor()
      case .rings: rings()
      case .burst: burst()
      case .curtain: curtain()
      }
    }

    private mutating func dunes() {
      glow(at: CGPoint(x: width * random.next(0.3, 0.72), y: height * 0.36), radius: min(width, height) * 0.13)
      for layer in 0..<4 {
        let depth = CGFloat(layer) / 3
        let phase = random.next(0, 6)
        let base = 0.5 + 0.13 * CGFloat(layer)
        let crest = (0...60).map { step -> CGPoint in
          let x = CGFloat(step) / 60
          let wave = sin(x * (2.4 + depth) + phase) * 0.06 + sin(x * 6 + phase * 2) * 0.012
          return CGPoint(x: x * width, y: (base + wave) * height)
        }
        ground(crest, [mixed(layer, 0.75 - 0.7 * depth), Self.color(look.ink, 0.98)])
        // 人站在最远那道沙脊上，背后是天空，才看得清轮廓。
        if layer == 0 { figure(at: crest[Int(random.next(22, 38))], height: height * 0.045) }
      }
    }

    private mutating func space() {
      stars(180)
      let radius = max(width, height) * 0.36
      let center = CGPoint(x: width * random.next(0.58, 0.8), y: height * 0.34)
      planet(center, radius * 0.5)
      context.saveGState()
      context.translateBy(x: center.x, y: center.y)
      context.rotate(by: -0.35)
      for ring in 0..<5 {
        let span = radius * (0.78 + CGFloat(ring) * 0.07)
        context.setStrokeColor(Self.color(look.glow, 0.5 - CGFloat(ring) * 0.08))
        context.setLineWidth(radius * 0.012)
        context.strokeEllipse(in: CGRect(x: -span, y: -span * 0.2, width: span * 2, height: span * 0.4))
      }
      context.restoreGState()
      // 近处一颗星球的弧线，边缘发光。
      let near = CGPoint(x: width * 0.5, y: height * 1.0 + width * 0.95)
      context.saveGState()
      context.setShadow(offset: .zero, blur: height * 0.09, color: Self.color(look.glow, 0.9))
      context.setFillColor(Self.color(look.ink))
      context.fillEllipse(in: CGRect(x: near.x - width * 1.1, y: near.y - width * 1.1, width: width * 2.2, height: width * 2.2))
      context.restoreGState()
    }

    private mutating func blast() {
      let center = CGPoint(x: width * 0.5, y: height * 0.56)
      for ray in 0..<28 {
        let angle = CGFloat(ray) / 28 * .pi * 2 + random.next(0, 0.15)
        let reach = max(width, height) * random.next(0.45, 1.0)
        context.setStrokeColor(Self.color(look.glow, 0.07))
        context.setLineWidth(width * random.next(0.004, 0.03))
        context.move(to: center)
        context.addLine(to: CGPoint(x: center.x + cos(angle) * reach, y: center.y + sin(angle) * reach))
        context.strokePath()
      }
      glow(at: center, radius: min(width, height) * 0.2)
      ground([CGPoint(x: 0, y: height * 0.72), CGPoint(x: width * 0.4, y: height * 0.69), CGPoint(x: width, y: height * 0.73)],
        [Self.color(look.ink), Self.color(look.ink)])
      figure(at: CGPoint(x: width * 0.5, y: height * 0.7), height: height * 0.09)
    }

    private mutating func clouds() {
      for layer in 0..<4 {
        let base = height * (0.34 + 0.13 * CGFloat(layer))
        for _ in 0..<9 {
          let center = CGPoint(x: random.next(-0.05, 1.05) * width, y: base + random.next(-0.03, 0.03) * height)
          for _ in 0..<7 {
            let radius = min(width, height) * random.next(0.05, 0.13)
            context.setFillColor(Self.color(look.glow, 0.5))
            context.fillEllipse(in: CGRect(x: center.x + random.next(-1.4, 1.4) * radius - radius, y: center.y - radius * random.next(0.5, 1.3), width: radius * 2, height: radius * 1.7))
          }
        }
      }
      fill(CGRect(x: 0, y: height * 0.78, width: width, height: height * 0.22), [Self.color(look.ink, 0.75), Self.color(look.ink)])
      ripples(from: 0.78, center: 0.5)
    }

    private mutating func city(from top: CGFloat, isGlowing: Bool = true) {
      if isGlowing { glow(at: CGPoint(x: width * random.next(0.25, 0.75), y: height * 0.3), radius: min(width, height) * 0.1) }
      for layer in 0..<3 {
        let depth = CGFloat(layer) / 2
        var x = -width * 0.02
        while x < width {
          let span = min(width, height) * random.next(0.06, 0.14)
          let roof = height * (top + 0.1 * CGFloat(layer) + random.next(0, 0.22))
          let tower = CGRect(x: x, y: roof, width: span, height: height - roof)
          fill(tower, [mixed(2, 0.55 - 0.5 * depth), Self.color(look.ink)])
          if layer > 0 { windows(in: tower, brightness: 0.25 + 0.45 * depth) }
          x += span * random.next(0.86, 1.25)
        }
      }
    }

    private mutating func windows(in tower: CGRect, brightness: CGFloat) {
      let cell = min(width, height) * 0.016
      var y = tower.minY + cell
      while y < min(tower.maxY, height) {
        var x = tower.minX + cell * 0.8
        while x < tower.maxX - cell {
          if random.next() < 0.3 {
            context.setFillColor(Self.color(look.glow, brightness * random.next(0.4, 1)))
            context.fill(CGRect(x: x, y: y, width: cell * 0.55, height: cell * 0.7))
          }
          x += cell * 1.3
        }
        y += cell * 1.7
      }
    }

    private mutating func sea() {
      let horizon = height * 0.6
      let sun = width * random.next(0.35, 0.65)
      glow(at: CGPoint(x: sun, y: horizon - min(width, height) * 0.09), radius: min(width, height) * 0.11)
      fill(CGRect(x: 0, y: horizon, width: width, height: height - horizon), [mixed(2, 0.5), Self.color(look.ink)])
      ripples(from: 0.6, center: sun / width)
      // 帆船。
      let hull = min(width, height) * 0.26
      let ship = CGPoint(x: width * random.next(0.2, 0.75), y: horizon + height * 0.045)
      context.setFillColor(Self.color(look.ink))
      polygon([(-0.5, -0.1), (0.52, -0.13), (0.38, 0.06), (-0.4, 0.06)], at: ship, scale: hull)
      for (mast, tall) in [(-0.22, 0.52), (0.1, 0.68)] {
        polygon([(mast - 0.008, -0.1), (mast + 0.008, -0.1), (mast + 0.008, -tall), (mast - 0.008, -tall)], at: ship, scale: hull)
        polygon([(mast - 0.15, -0.17), (mast + 0.13, -0.17), (mast + 0.1, -tall * 0.92), (mast - 0.09, -tall * 0.92)], at: ship, scale: hull)
      }
    }

    private mutating func forest() {
      glow(at: CGPoint(x: width * random.next(0.3, 0.7), y: height * 0.32), radius: min(width, height) * 0.1)
      for layer in 0..<4 {
        let depth = CGFloat(layer) / 3
        let base = height * (0.58 + 0.12 * CGFloat(layer))
        let tall = height * (0.13 + 0.07 * CGFloat(layer))
        context.setFillColor(mixed(2, 0.62 - 0.6 * depth))
        context.fill(CGRect(x: 0, y: base, width: width, height: height - base))
        var x = -tall * 0.2
        while x < width + tall * 0.2 {
          let top = tall * random.next(0.65, 1.15)
          for tier in 0..<3 {
            let half = 0.13 + 0.05 * CGFloat(tier)
            let peak = -1 + 0.26 * CGFloat(tier)
            polygon([(0, peak), (half, peak + 0.42), (-half, peak + 0.42)], at: CGPoint(x: x, y: base + top * 0.06), scale: top)
          }
          x += tall * random.next(0.16, 0.34)
        }
      }
      figure(at: CGPoint(x: width * random.next(0.4, 0.6), y: height * 0.97), height: height * 0.12)
    }

    private mutating func mountains() {
      context.setFillColor(Self.color(look.glow, 0.9))
      let sun = min(width, height) * 0.09
      context.fillEllipse(in: CGRect(x: width * 0.66, y: height * 0.2, width: sun * 2, height: sun * 2))
      for layer in 0..<4 {
        let depth = CGFloat(layer) / 3
        let base = height * (0.46 + 0.13 * CGFloat(layer))
        var y = base
        let ridge = (0...26).map { step -> CGPoint in
          y = min(max(y + random.next(-0.065, 0.065) * height, base - height * 0.13), base + height * 0.06)
          return CGPoint(x: CGFloat(step) / 26 * width, y: y)
        }
        ground(ridge, [mixed(2, 0.8 - 0.75 * depth), mixed(1, 0.95 - 0.4 * depth)])
      }
    }

    private mutating func corridor() {
      let vanishing = CGPoint(x: width * random.next(0.44, 0.56), y: height * 0.44)
      let steps = 11
      for step in 0..<steps {
        let scale = pow(0.74, CGFloat(step))
        let next = pow(0.74, CGFloat(step + 1))
        func frame(_ scale: CGFloat) -> CGRect {
          CGRect(x: vanishing.x * (1 - scale), y: vanishing.y * (1 - scale), width: width * scale, height: height * scale)
        }
        let light = 0.28 + 0.72 * CGFloat(step) / CGFloat(steps)
        context.setFillColor(blend(look.ink, look.sky[2], light))
        context.fill(frame(scale))
        let outer = frame(scale), inner = frame(next)
        context.setFillColor(blend(look.ink, look.sky[1], light))
        for side in [(outer.minX, inner.minX), (outer.maxX, inner.maxX)] {
          context.addLines(between: [
            CGPoint(x: side.0, y: outer.minY), CGPoint(x: side.1, y: inner.minY), CGPoint(x: side.1, y: inner.maxY), CGPoint(x: side.0, y: outer.maxY),
          ])
          context.fillPath()
        }
        // 顶灯。
        let middle = (outer.width + inner.width) / 2
        context.setFillColor(Self.color(look.glow, 0.85))
        context.addLines(between: [
          CGPoint(x: outer.midX - middle * 0.13, y: outer.minY + (inner.minY - outer.minY) * 0.25), CGPoint(x: outer.midX + middle * 0.13, y: outer.minY + (inner.minY - outer.minY) * 0.25),
          CGPoint(x: outer.midX + middle * 0.105, y: outer.minY + (inner.minY - outer.minY) * 0.7), CGPoint(x: outer.midX - middle * 0.105, y: outer.minY + (inner.minY - outer.minY) * 0.7),
        ])
        context.fillPath()
      }
      figure(at: CGPoint(x: vanishing.x, y: height * 0.68), height: height * 0.24)
    }

    private mutating func rings() {
      let center = CGPoint(x: width * 0.5, y: height * 0.46)
      let reach = max(width, height) * 0.72
      for ring in 0..<13 {
        let radius = reach * pow(0.79, CGFloat(ring))
        let light = CGFloat(ring) / 12
        let oval = CGRect(x: center.x - radius, y: center.y - radius * 0.62 + light * height * 0.12, width: radius * 2, height: radius * 1.24)
        context.setFillColor(blend(look.ink, look.sky[2], light * (ring.isMultiple(of: 2) ? 1 : 0.55)))
        context.fillEllipse(in: oval)
        context.setStrokeColor(Self.color(look.glow, 0.12 + 0.2 * light))
        context.setLineWidth(radius * 0.012)
        context.strokeEllipse(in: oval)
        for lamp in 0..<18 where ring < 9 {
          let angle = CGFloat(lamp) / 18 * .pi * 2 + CGFloat(ring) * 0.4
          let dot = radius * 0.014
          context.setFillColor(Self.color(look.glow, random.next(0.2, 0.9)))
          context.fillEllipse(in: CGRect(x: oval.midX + cos(angle) * oval.width * 0.47 - dot, y: oval.midY + sin(angle) * oval.height * 0.47 - dot, width: dot * 2, height: dot * 2))
        }
      }
      glow(at: CGPoint(x: center.x, y: center.y + height * 0.12), radius: min(width, height) * 0.05)
    }

    private mutating func burst() {
      let center = CGPoint(x: width * random.next(0.4, 0.6), y: height * 0.42)
      let hues = look.sky + [look.glow]
      for ring in 0..<9 {
        let radius = max(width, height) * (0.62 - 0.065 * CGFloat(ring))
        var angle = random.next(0, 6)
        for _ in 0..<14 {
          let span = random.next(0.12, 0.6)
          context.setStrokeColor(Self.color(hues[Int(random.next() * 3.99)], random.next(0.35, 0.9)))
          context.setLineWidth(max(width, height) * 0.045)
          context.addArc(center: center, radius: radius, startAngle: angle, endAngle: angle + span, clockwise: false)
          context.strokePath()
          angle += span + random.next(0, 0.2)
        }
      }
      glow(at: center, radius: min(width, height) * 0.1)
    }

    private mutating func curtain() {
      let folds = 16
      for fold in 0..<folds {
        let left = width * CGFloat(fold) / CGFloat(folds)
        let rect = CGRect(x: left, y: 0, width: width / CGFloat(folds) + 1, height: height)
        context.saveGState()
        context.clip(to: rect)
        context.drawLinearGradient(
          Self.gradient([Self.color(look.ink, 0.75), Self.color(look.sky[1], 0.25), Self.color(look.ink, 0.75)]),
          start: rect.origin, end: CGPoint(x: rect.maxX, y: 0), options: [])
        context.restoreGState()
      }
      glow(at: CGPoint(x: width * 0.5, y: height * 0.42), radius: min(width, height) * 0.16)
      fill(CGRect(x: 0, y: height * 0.8, width: width, height: height * 0.2), [Self.color(look.ink, 0.9), Self.color(look.ink)])
      figure(at: CGPoint(x: width * 0.44, y: height * 0.86), height: height * 0.3)
      figure(at: CGPoint(x: width * 0.57, y: height * 0.86), height: height * 0.32)
    }

    // MARK: - 人像

    /// 不知道是谁时（影评作者）随便画。演员和账号不画胡子和白发，免得年纪对不上。
    mutating func drawPortrait(isWoman: Bool?) {
      let hue = random.next()
      let back = [0x2B3A4A, 0x4A3A32, 0x2F4A41, 0x4B3350, 0x5A4A2A, 0x37405E][Int(hue * 5.99)] as UInt32
      fill(CGRect(origin: .zero, size: size), [blend(back, 0xFFFFFF, 0.45), Self.color(back), blend(back, 0x000000, 0.45)])
      let unit = width
      let center = CGPoint(x: width / 2, y: height * 0.42)
      let skin = [0xE8B998, 0xC98E68, 0x9A6243, 0xF0CDB0][Int(random.next() * 3.99)] as UInt32
      let hair = [0x1C1512, 0x3A2418, 0x6B4524, 0x2A1E1C, 0x8F8A84][Int(random.next() * (isWoman == nil ? 4.99 : 3.99))] as UInt32
      let clothes = [0x1E2733, 0x5C2B2B, 0x26443C, 0xE9E4DA, 0x3B2F52][Int(random.next() * 4.99)] as UInt32
      let style = isWoman.map { $0 ? Int(random.next() * 1.99) : 2 } ?? Int(random.next() * 3.99)
      context.setFillColor(Self.color(hair))
      if style == 0 {
        context.addPath(CGPath(roundedRect: CGRect(x: center.x - unit * 0.27, y: center.y - unit * 0.3, width: unit * 0.54, height: unit * 0.78), cornerWidth: unit * 0.25, cornerHeight: unit * 0.25, transform: nil))
        context.fillPath()
      }
      if style == 1 { context.fillEllipse(in: CGRect(x: center.x - unit * 0.11, y: center.y - unit * 0.45, width: unit * 0.22, height: unit * 0.22)) }
      context.setFillColor(blend(skin, 0x000000, 0.18))
      context.addPath(CGPath(roundedRect: CGRect(x: center.x - unit * 0.09, y: center.y + unit * 0.12, width: unit * 0.18, height: unit * 0.3), cornerWidth: unit * 0.05, cornerHeight: unit * 0.05, transform: nil))
      context.fillPath()
      context.setFillColor(Self.color(clothes))
      context.addPath(CGPath(roundedRect: CGRect(x: center.x - unit * 0.42, y: center.y + unit * 0.34, width: unit * 0.84, height: height), cornerWidth: unit * 0.24, cornerHeight: unit * 0.24, transform: nil))
      context.fillPath()
      context.setFillColor(Self.color(hair))
      context.fillEllipse(in: CGRect(x: center.x - unit * 0.215, y: center.y - unit * 0.32, width: unit * 0.43, height: unit * 0.4))
      context.setFillColor(Self.color(skin))
      context.fillEllipse(in: CGRect(x: center.x - unit * 0.18, y: center.y - unit * 0.24, width: unit * 0.36, height: unit * 0.48))
      context.saveGState()
      context.addEllipse(in: CGRect(x: center.x - unit * 0.18, y: center.y - unit * 0.24, width: unit * 0.36, height: unit * 0.48))
      context.clip()
      context.setFillColor(Self.color(hair))
      let fringe = random.next(-0.1, 0.1)
      context.fillEllipse(in: CGRect(x: center.x + unit * (fringe - 0.24), y: center.y - unit * 0.42, width: unit * 0.48, height: unit * 0.3))
      if style == 3 { context.fillEllipse(in: CGRect(x: center.x - unit * 0.14, y: center.y + unit * 0.13, width: unit * 0.28, height: unit * 0.24)) }
      context.restoreGState()
    }

    // MARK: - 文字

    /// 片名放在中间偏下，让开 App 画在四角的图标。
    mutating func drawPosterTitle(_ title: String, original: String) {
      let isBright = look.scene == .clouds
      fill(CGRect(x: 0, y: height * 0.45, width: width, height: height * 0.55),
        isBright ? [Self.color(0xFFFFFF, 0), Self.color(0xFFFFFF, 0.35)] : [Self.color(0x000000, 0), Self.color(0x000000, 0.6)])
      let color = isBright ? Self.color(0x1E3340) : Self.color(0xFFFFFF)
      let size = width * (title.count > 12 ? 0.085 : title.count > 5 ? 0.115 : title.count > 4 ? 0.14 : 0.175)
      let block = text(title, size: size, color: color, spacing: size * 0.06)
      let caption = original == title ? nil : text(original.uppercased(), size: width * 0.036, color: color.copy(alpha: 0.75)!, spacing: width * 0.006)
      let inset = width * 0.1
      let gap = width * 0.03
      let titleHeight = Self.height(of: block, width: width - inset * 2)
      let captionHeight = caption.map { Self.height(of: $0, width: width - inset * 2) } ?? 0
      let top = height * 0.8 - titleHeight - captionHeight - gap
      draw(block, in: CGRect(x: inset, y: top, width: width - inset * 2, height: titleHeight))
      if let caption { draw(caption, in: CGRect(x: inset, y: top + titleHeight + gap, width: width - inset * 2, height: captionHeight)) }
    }

    /// 媒体库封面：左边库名，右边几张海报。
    mutating func drawLibraryCover(_ name: String, posters: [CGImage]) {
      fill(CGRect(origin: .zero, size: size), [blend(look.sky[1], 0x000000, 0.35), blend(look.sky[0], 0x000000, 0.2), Self.color(look.ink)])
      for (index, poster) in posters.enumerated().reversed() {
        context.saveGState()
        context.translateBy(x: width * (0.6 + 0.17 * CGFloat(index)), y: height * (0.52 + 0.05 * CGFloat(index)))
        context.rotate(by: 0.12)
        let frame = CGRect(x: -width * 0.13, y: -height * 0.36, width: width * 0.26, height: width * 0.39)
        context.setShadow(offset: CGSize(width: -6, height: 6), blur: 24, color: Self.color(0x000000, 0.7))
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 14, cornerHeight: 14, transform: nil))
        context.setFillColor(Self.color(look.ink))
        context.fillPath()
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 14, cornerHeight: 14, transform: nil))
        context.clip()
        context.translateBy(x: 0, y: frame.midY)
        context.scaleBy(x: 1, y: -1)
        context.draw(poster, in: CGRect(x: frame.minX, y: -frame.height / 2, width: frame.width, height: frame.height))
        context.restoreGState()
      }
      let label = text(name, size: height * 0.17, color: Self.color(0xFFFFFF), spacing: 2, alignment: .left)
      draw(label, in: CGRect(x: width * 0.08, y: height * 0.4, width: width * 0.4, height: Self.height(of: label, width: width * 0.4)))
    }

    private func text(_ string: String, size: CGFloat, color: CGColor, spacing: CGFloat, alignment: CTTextAlignment = .center) -> NSAttributedString {
      var alignment = alignment
      let paragraph = withUnsafePointer(to: &alignment) {
        [CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)].withUnsafeBufferPointer {
          CTParagraphStyleCreate($0.baseAddress!, $0.count)
        }
      }
      return NSAttributedString(string: string, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateUIFontForLanguage(.emphasizedSystem, size, "zh-Hans" as CFString)!,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key(kCTKernAttributeName as String): spacing,
        NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
      ])
    }

    private static func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
      CTFramesetterSuggestFrameSizeWithConstraints(
        CTFramesetterCreateWithAttributedString(text), CFRange(), nil, CGSize(width: width, height: 4000), nil).height.rounded(.up) + 2
    }

    private func draw(_ text: NSAttributedString, in rect: CGRect) {
      context.saveGState()
      context.setShadow(offset: .zero, blur: 10, color: Self.color(0x000000, look.scene == .clouds ? 0 : 0.5))
      context.translateBy(x: rect.minX, y: rect.maxY)
      context.scaleBy(x: 1, y: -1)
      let frame = CTFramesetterCreateFrame(
        CTFramesetterCreateWithAttributedString(text), CFRange(), CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil), nil)
      CTFrameDraw(frame, context)
      context.restoreGState()
    }

    // MARK: - 画法

    private func fill(_ rect: CGRect, _ colors: [CGColor]) {
      context.saveGState()
      context.clip(to: rect)
      context.drawLinearGradient(Self.gradient(colors), start: rect.origin, end: CGPoint(x: rect.minX, y: rect.maxY), options: [])
      context.restoreGState()
    }

    /// 从一条起伏的线一直填到底。
    private func ground(_ edge: [CGPoint], _ colors: [CGColor]) {
      context.saveGState()
      context.addLines(between: [CGPoint(x: 0, y: height)] + edge + [CGPoint(x: width, y: height)])
      context.clip()
      context.drawLinearGradient(
        Self.gradient(colors), start: CGPoint(x: 0, y: edge.map(\.y).min()!), end: CGPoint(x: width * 0.2, y: height), options: [.drawsAfterEndLocation])
      context.restoreGState()
    }

    private func glow(at center: CGPoint, radius: CGFloat) {
      context.drawRadialGradient(
        Self.gradient([Self.color(look.glow, 0.85), Self.color(look.glow, 0.25), Self.color(look.glow, 0)]),
        startCenter: center, startRadius: radius * 0.7, endCenter: center, endRadius: radius * 4, options: [])
      context.setFillColor(Self.color(look.glow))
      context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }

    private func planet(_ center: CGPoint, _ radius: CGFloat) {
      context.saveGState()
      context.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
      context.clip()
      let light = CGPoint(x: center.x - radius * 0.45, y: center.y - radius * 0.4)
      context.drawRadialGradient(
        Self.gradient([Self.color(look.glow), Self.color(look.sky[2]), Self.color(look.ink)]),
        startCenter: light, startRadius: 0, endCenter: light, endRadius: radius * 1.75, options: [.drawsAfterEndLocation])
      context.restoreGState()
    }

    private mutating func stars(_ count: Int) {
      for _ in 0..<count {
        let radius = min(width, height) * random.next(0.0008, 0.0032)
        context.setFillColor(Self.color(0xFFFFFF, random.next(0.25, 0.95)))
        context.fillEllipse(in: CGRect(x: random.next() * width, y: random.next() * height, width: radius * 2, height: radius * 2))
      }
    }

    private mutating func ripples(from top: CGFloat, center: CGFloat) {
      for row in 0..<26 {
        let depth = CGFloat(row) / 26
        let span = width * (0.05 + 0.2 * depth) * random.next(0.4, 1.2)
        let x = width * center + random.next(-0.5, 0.5) * width * 0.16 * (0.3 + depth) - span / 2
        context.setFillColor(Self.color(look.glow, 0.5 * (1 - depth) + 0.08))
        context.fill(CGRect(x: x, y: height * (top + (1 - top) * depth), width: span, height: height * 0.0035 * (1 + depth)))
      }
    }

    /// 站着的人影，`foot` 是脚下的位置。
    private func figure(at foot: CGPoint, height tall: CGFloat) {
      context.setFillColor(Self.color(look.ink))
      context.fillEllipse(in: CGRect(x: foot.x - tall * 0.075, y: foot.y - tall, width: tall * 0.15, height: tall * 0.17))
      polygon([(-0.13, -0.8), (0.13, -0.8), (0.17, -0.38), (0.1, -0.36), (0.09, 0), (0.02, 0), (0, -0.34), (-0.02, 0), (-0.09, 0), (-0.1, -0.36), (-0.17, -0.38)],
        at: foot, scale: tall)
    }

    private func polygon(_ points: [(CGFloat, CGFloat)], at origin: CGPoint, scale: CGFloat) {
      context.addLines(between: points.map { CGPoint(x: origin.x + $0.0 * scale, y: origin.y + $0.1 * scale) })
      context.closePath()
      context.fillPath()
    }

    /// 远处偏天空的颜色，近处偏深。
    private func mixed(_ stop: Int, _ sky: CGFloat) -> CGColor { blend(look.ink, look.sky[min(stop, 2)], max(0, min(1, sky))) }

    private func blend(_ from: UInt32, _ to: UInt32, _ amount: CGFloat) -> CGColor {
      let a = Self.parts(from), b = Self.parts(to)
      return CGColor(srgbRed: a.0 + (b.0 - a.0) * amount, green: a.1 + (b.1 - a.1) * amount, blue: a.2 + (b.2 - a.2) * amount, alpha: 1)
    }

    private static func parts(_ hex: UInt32) -> (CGFloat, CGFloat, CGFloat) {
      (CGFloat(hex >> 16 & 0xFF) / 255, CGFloat(hex >> 8 & 0xFF) / 255, CGFloat(hex & 0xFF) / 255)
    }

    private static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
      let part = parts(hex)
      return CGColor(srgbRed: part.0, green: part.1, blue: part.2, alpha: alpha)
    }

    private static func gradient(_ colors: [CGColor]) -> CGGradient {
      CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
    }

    /// 固定的伪随机数，保证每次画出来一样。
    private struct Random {
      var state: UInt64
      mutating func next() -> CGFloat {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return CGFloat((state >> 33) % 100_000) / 100_000
      }
      mutating func next(_ low: CGFloat, _ high: CGFloat) -> CGFloat { low + (high - low) * next() }
    }
  }
#endif
