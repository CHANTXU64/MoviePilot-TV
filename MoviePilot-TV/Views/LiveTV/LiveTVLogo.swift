import Kingfisher
import SwiftUI

/// 台标。多数台标是给深色背景做的，固定垫深色底，聚焦成白底时也看得清。
struct LiveTVLogo: View {
  let url: URL?
  let size: CGSize

  var body: some View {
    KFImage(url)
      .downsampling(size: CGSize(width: size.width * 2, height: size.height * 2))
      .cacheOriginalImage()
      .placeholder {
        Image(systemName: AppSymbol.liveTV)
          .font(.system(size: size.height * 0.4))
          .foregroundStyle(.white.opacity(0.4))
      }
      .resizable()
      .scaledToFit()
      .padding(size.height * 0.1)
      .frame(width: size.width, height: size.height)
      .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: size.height * 0.14, style: .continuous))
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
