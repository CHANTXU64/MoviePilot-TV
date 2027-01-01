import Kingfisher
import SwiftUI

/// 台标。多数台标是给深色背景做的，固定垫深色底，聚焦成白底时也看得清。
struct LiveTVLogo: View {
  /// 底块的颜色，节目单里的台标也用它。
  static let plateColor = UIColor(white: 0.16, alpha: 1)

  let url: URL?
  let size: CGSize
  var name: String?
  /// 台标离底块边缘的距离和底块的圆角；不指定时按高度算。
  var inset: CGFloat?
  var cornerRadius: CGFloat?

  /// 远端台标缺失时仍能区分频道，保留央视的台号和加号。
  nonisolated static func initials(_ name: String?) -> String? {
    guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
    if let match = name.firstMatch(of: #/^(?:CCTV|CETV)[\s-]*([0-9]{1,2}[+K]?)/#) {
      return String(match.1)
    }
    return String(name.prefix(2))
  }

  var body: some View {
    KFImage(url)
      .downsampling(size: CGSize(width: size.width * 2, height: size.height * 2))
      .cacheOriginalImage()
      .placeholder {
        if let initials = Self.initials(name) {
          Text(initials)
            .font(.system(size: size.height * 0.43, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.86))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        } else {
          Image(systemName: AppSymbol.liveTV)
            .font(.system(size: size.height * 0.4))
            .foregroundStyle(.white.opacity(0.5))
        }
      }
      .resizable()
      .scaledToFit()
      .padding(inset ?? size.height * 0.1)
      .frame(width: size.width, height: size.height)
      .background(
        Color(uiColor: Self.plateColor),
        in: RoundedRectangle(cornerRadius: cornerRadius ?? size.height * 0.14, style: .continuous))
      .accessibilityHidden(true)
  }
}

/// 节目播到哪了。
struct LiveTVProgressBar: View {
  let program: LiveTVProgram
  let now: Date

  var body: some View {
    Capsule()
      .fill(.white.opacity(0.2))
      .overlay(alignment: .leading) {
        GeometryReader { geometry in
          Capsule().fill(.white).frame(width: geometry.size.width * program.progress(at: now))
        }
      }
      .frame(height: 6)
      .accessibilityHidden(true)
  }
}
