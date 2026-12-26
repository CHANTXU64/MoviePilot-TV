import SwiftUI
import UIKit

/// 账号头像：用 MoviePilot 里上传的头像；没上传或读不出来时显示用户名首字母，底色按账号固定。
struct AccountAvatar: View {
  let account: AccountSummary
  let size: CGFloat
  /// 解码过的头像。缩略图内容变化后文件名也会变，按地址共用不会拿到旧图；
  /// 同一头像再次出现时直接显示，不先闪一下首字母。
  private static let decodedImages = NSCache<NSURL, UIImage>()
  @State private var decoded: (url: URL, image: UIImage)?

  private var image: UIImage? {
    guard let url = account.avatar else { return nil }
    if let decoded, decoded.url == url { return decoded.image }
    return Self.decodedImages.object(forKey: url as NSURL)
  }

  var body: some View {
    ZStack {
      // 首字母不垫在头像下面，否则淡入淡出时会透出来。
      if let image {
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else {
        Circle()
          .fill(Self.color(for: account.id))
        Text(Self.initial(of: account.username))
          .font(.system(size: size * 0.44, weight: .semibold))
          .foregroundStyle(.white)
      }
    }
    .frame(width: size, height: size)
    .clipShape(Circle())
    .accessibilityHidden(true)
    .task(id: account.avatar) {
      guard let url = account.avatar, url.isFileURL else { return }
      if let image {
        decoded = (url, image)
        return
      }
      let loaded = await Task.detached(priority: .userInitiated) {
        UIImage(contentsOfFile: url.path)?.preparingForDisplay()
      }.value
      guard let loaded, !Task.isCancelled else { return }
      Self.decodedImages.setObject(loaded, forKey: url as NSURL)
      decoded = (url, loaded)
    }
  }

  nonisolated static func isEmbeddedImage(_ value: String) -> Bool {
    let prefix = "data:image/"
    return value.prefix(prefix.count + 8).trimmingCharacters(in: .whitespaces).lowercased().hasPrefix(prefix)
  }

  /// `data:image/png;base64,...` 里的图片数据；不是 base64 的 data URL 返回空。
  nonisolated static func embeddedImageData(_ avatar: String?) -> Data? {
    guard let avatar, isEmbeddedImage(avatar),
      let marker = avatar.range(of: ";base64,", options: .caseInsensitive)
    else { return nil }
    return Data(base64Encoded: String(avatar[marker.upperBound...]), options: .ignoreUnknownCharacters)
  }

  nonisolated static func initial(of username: String) -> String {
    username.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() } ?? "?"
  }

  /// 底色按账号身份取，每次启动都一样（不用 `hashValue`，它每次运行都会变）。
  nonisolated static func colorIndex(for id: AccountSummary.ID) -> Int { colorIndex(for: id.uuidString) }

  nonisolated private static func colorIndex(for key: String) -> Int {
    var hash: UInt32 = 2_166_136_261
    for byte in key.utf8 {
      hash = (hash ^ UInt32(byte)) &* 16_777_619
    }
    return Int(hash % UInt32(palette.count))
  }

  static func color(for id: AccountSummary.ID) -> Color { color(for: id.uuidString) }

  /// 不是本机账号时按名字取底色。
  static func color(for name: String) -> Color {
    let (red, green, blue) = palette[colorIndex(for: name)]
    return Color(red: red, green: green, blue: blue)
  }

  /// 压暗的几种颜色，白色首字母在上面都看得清。
  nonisolated private static let palette: [(Double, Double, Double)] = [
    (0.18, 0.53, 0.50),  // 青
    (0.46, 0.36, 0.68),  // 紫
    (0.25, 0.43, 0.68),  // 蓝
    (0.70, 0.42, 0.22),  // 橙
    (0.66, 0.30, 0.43),  // 玫红
    (0.33, 0.52, 0.30),  // 绿
  ]
}

/// 设置页里一个账号的行：头像、用户名、身份和地址。
struct AccountRowLabel: View {
  enum Accessory {
    case none
    case current
    case disclosure
  }

  let account: AccountSummary
  var avatarSize: CGFloat = 64
  var accessory: Accessory = .none
  @Environment(\.isFocused) private var isFocused

  var body: some View {
    HStack(spacing: 24) {
      AccountAvatar(account: account, size: avatarSize)
        .accountSpinnerSpot(account.id)

      VStack(alignment: .leading, spacing: 4) {
        Text(account.username)
          .font(.body.bold())
        subtitle
          .font(.caption)
      }
      .lineLimit(1)

      Spacer(minLength: 16)

      switch accessory {
      case .none:
        EmptyView()
      case .current:
        Image(systemName: AppSymbol.selected)
          .foregroundStyle(.secondary)
          .accessibilityLabel("当前账号")
      case .disclosure:
        Image(systemName: AppSymbol.disclosure)
          .foregroundStyle(.secondary)
      }
    }
    .padding(.vertical, 6)
  }

  private var subtitle: Text {
    let base = Text(account.subtitle).foregroundStyle(.secondary)
    guard account.needsSignIn else { return base }
    // 聚焦时底色变白，橙色看不清，改用和用户名一样的深色。
    return base + Text(" · 需要重新登录")
      .foregroundStyle(isFocused ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange))
  }
}

/// 设置页左侧聚焦账号时的大头像。账号页再列出服务器、身份、登录信息和版本。
struct AccountSettingsPreview: View {
  let account: AccountSummary
  let showsDetails: Bool
  let currentVersion: String?

  var body: some View {
    VStack(spacing: 0) {
      // 设置首页和账号页用同一尺寸，进出账号页时头像和名字留在原位。
      AccountAvatar(account: account, size: 240)

      Text(account.username)
        .font(.title3.bold())
        .lineLimit(1)
        .padding(.top, 30)

      if showsDetails {
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 12) {
          detailRow("服务器", account.serverURL)
          detailRow("身份", account.roleText)
          detailRow("登录信息", account.credentialText)
          if let version = currentVersion ?? account.backendVersion, !version.isEmpty {
            detailRow("MoviePilot", version)
          }
        }
        .font(.callout)
        .frame(width: 540)
        .padding(.top, 30)
      } else {
        Text(account.subtitle)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .padding(.top, 8)
      }
    }
    .frame(width: 600)
  }

  private func detailRow(_ title: String, _ value: String) -> some View {
    GridRow {
      Text(title)
        .foregroundStyle(.secondary)
      Text(value)
        .lineLimit(1)
        .truncationMode(.middle)
        .gridColumnAlignment(.trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
  }
}
