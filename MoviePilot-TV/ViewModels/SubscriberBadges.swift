import Combine
import ImageIO
import SwiftUI

/// 服务器上的一个用户，只取标出订阅者要用的。
nonisolated struct ServerUser: Decodable, Equatable, Sendable {
  let name: String
  let avatar: String?
}

/// 已安装的插件。插件加的订阅，订阅者写的是插件的显示名。
nonisolated struct InstalledPlugin: Decodable, Equatable, Sendable {
  let plugin_name: String?
  let plugin_icon: String?
}

/// 订阅是谁加的，画在卡片右上角，也用在订阅者菜单里。
nonisolated struct SubscriberBadge: Equatable, Sendable {
  /// `other` 是 Seerr、消息机器人这类外部名字。
  enum Kind: Sendable { case user, plugin, other }

  let kind: Kind
  let name: String
  let image: UIImage?
  /// 画好的圆形标识。菜单里只能放图片。
  let mark: UIImage

  @MainActor
  init(kind: Kind, name: String, image: UIImage?) {
    self.kind = kind
    self.name = name
    self.image = image
    let renderer = ImageRenderer(content: SubscriberMark(kind: kind, name: name, image: image))
    // 4K 屏是 2 倍，卡片聚焦还要再放大。
    renderer.scale = 3
    mark = renderer.uiImage ?? UIImage()
  }

  var accessibilityText: String { kind == .plugin ? "插件「\(name)」订阅" : "\(name) 订阅" }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.kind == rhs.kind && lhs.name == rhs.name && lhs.image === rhs.image
  }
}

/// 管理员看得到所有人的订阅，靠右上角的头像区分是谁加的。
///
/// 服务器有几个用户，或订阅来自几个不同的来源时才标。名字怎么归类、插件用什么图标和 Web 的
/// `subscribeSource.ts` 相同。普通用户只看得到自己的订阅，也读不了用户列表，不标。
@MainActor
final class SubscriberBadges: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published private(set) var badges: [String: SubscriberBadge] = [:]

  private let apiService: APIService
  /// 按图片来源记着解码好的小图，再次进来不用重新下载。
  private var images: [String: UIImage] = [:]

  init(apiService: APIService) { self.apiService = apiService }

  func badge(for subscribe: Subscribe) -> SubscriberBadge? { Self.name(of: subscribe).flatMap { badges[$0] } }

  /// 菜单里的顺序：按名字排。
  func badges(for names: Set<String>) -> [SubscriberBadge] {
    names.compactMap { badges[$0] }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  nonisolated static func name(of subscribe: Subscribe) -> String? {
    MediaIdentifier.normalizedString(subscribe.username)
  }

  /// 读不到用户列表时，有几个来源就先画首字；只有一个来源分不出要不要标，保持原样。
  /// 下次进来或订阅者有变化时再读。
  func load(names: Set<String>) async {
    guard apiService.canRequestSuperUserEndpoints, !names.isEmpty else { return publish([:]) }
    let session = apiService.sessionSnapshot()
    var isCurrent: Bool { !Task.isCancelled && apiService.isSessionUnchanged(from: session) }

    var users: [ServerUser]?
    do {
      users = try await apiService.fetchUsers()
    } catch {
      if !(error is CancellationError) { Logger.debug("读取用户列表失败，订阅者先画首字: \(error)") }
    }
    guard isCurrent else { return }
    guard names.count > 1 || (users?.count ?? 0) > 1 else {
      if users != nil { publish([:]) }
      return
    }

    let avatars = Dictionary((users ?? []).map { ($0.name, $0.avatar) }, uniquingKeysWith: { first, _ in first })
    var plugins: [String: String?] = [:]
    var isComplete = users != nil
    if !names.subtracting(avatars.keys).isEmpty {
      let installed = try? await apiService.fetchInstalledPlugins()
      guard isCurrent else { return }
      if installed == nil { isComplete = false }
      plugins = Dictionary(
        (installed ?? []).compactMap { plugin in plugin.plugin_name.map { ($0, plugin.plugin_icon) } },
        uniquingKeysWith: { first, _ in first })
    }

    var ready: [String: SubscriberBadge] = [:]
    var pending: [(kind: SubscriberBadge.Kind, name: String, source: String)] = []
    for name in names {
      let kind: SubscriberBadge.Kind = avatars[name] != nil ? .user : plugins[name] != nil ? .plugin : .other
      // 名单没读全，认不出来的可能是用户或插件：标好的不改成首字。
      if kind == .other, !isComplete, let marked = badges[name] {
        ready[name] = marked
        continue
      }
      let source = switch kind {
      case .user: MediaIdentifier.normalizedString(avatars[name] ?? nil)
      case .plugin: apiService.pluginIconURL(plugins[name] ?? nil)?.absoluteString
      case .other: String?.none
      }
      if let source, images[source] == nil {
        pending.append((kind, name, source))
        // 换了头像时，新图读出来以前先留着旧的。
        ready[name] = badges[name]
      } else {
        ready[name] = SubscriberBadge(kind: kind, name: name, image: source.flatMap { images[$0] })
      }
    }
    publish(ready)

    // 图片读完再标，不先闪一下首字。
    await withTaskGroup(of: (SubscriberBadge.Kind, String, String, UIImage?).self) { group in
      for (kind, name, source) in pending {
        group.addTask { [weak self] in (kind, name, source, await self?.image(from: source)) }
      }
      for await (kind, name, source, image) in group {
        guard isCurrent else { return }
        if let image { images[source] = image }
        badges[name] = SubscriberBadge(kind: kind, name: name, image: image)
      }
    }
  }

  private func publish(_ value: [String: SubscriberBadge]) {
    if badges != value { badges = value }
  }

  /// 头像可以是网络地址，也可以是直接存在用户资料里的图片数据。
  private func image(from source: String) async -> UIImage? {
    if AccountAvatar.isEmbeddedImage(source) {
      return await Task.detached(priority: .utility) {
        AccountAvatar.embeddedImageData(source).flatMap(Self.thumbnail)
      }.value
    }
    guard let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased()),
      let data = try? await apiService.fetchTopShelfImageResource(at: url).data
    else { return nil }
    return await Task.detached(priority: .utility) { Self.thumbnail(data) }.value
  }

  /// 标识画出来是 132 像素。
  nonisolated private static func thumbnail(_ data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: 160,
      ] as CFDictionary)
    else { return nil }
    return UIImage(cgImage: image)
  }
}

/// 圆形标识：头像或插件图标；没有或读不出来时用户画首字，插件画拼图图标。
private struct SubscriberMark: View {
  private static let size: CGFloat = 44

  let kind: SubscriberBadge.Kind
  let name: String
  let image: UIImage?

  var body: some View {
    ZStack {
      if let image {
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else if kind == .plugin {
        Color.black.opacity(0.75)
        Image(systemName: AppSymbol.plugin)
          .font(.system(size: Self.size * 0.5))
          .foregroundStyle(.white)
      } else {
        AccountAvatar.color(for: name)
        Text(AccountAvatar.initial(of: name))
          .font(.system(size: Self.size * 0.5, weight: .semibold))
          .foregroundStyle(.white)
      }
    }
    .frame(width: Self.size, height: Self.size)
    .clipShape(Circle())
  }
}
