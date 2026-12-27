import CryptoKit
import ImageIO
import UIKit

/// 只在当前账号取得用户资料后下载。缩略图跟随本次登录，首次补齐 owner 不改变缓存地址。
@MainActor
final class AccountAvatarCache {
  nonisolated deinit {}

  private struct Source: Equatable {
    let recordID: UUID
    let loginID: UUID
    let digest: String
  }

  private let root: URL
  // 只在本次运行中记住已处理的来源。远程地址不变时，下次冷启动仍能更新图片。
  private var rendered: [UUID: (source: Source, file: URL)] = [:]
  private var emptyAccount: UUID?
  private var updating: (source: Source, instanceID: UUID)?
  private var task: Task<Void, Never>?

  #if TESTING
    var updateTaskForTesting: Task<Void, Never>? { task }
  #endif

  init(root: URL = URL.cachesDirectory.appendingPathComponent("AccountAvatars", isDirectory: true)) {
    self.root = root
  }

  private func directory(_ id: UUID) -> URL {
    root.appendingPathComponent(id.uuidString, isDirectory: true)
  }

  private func fingerprint(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  func thumbnail(for row: StoredAccount) -> URL? {
    let files = try? FileManager.default.contentsOfDirectory(at: directory(row.id), includingPropertiesForKeys: nil)
    return files?.first { $0.lastPathComponent.hasPrefix(row.loginID.uuidString + "-") && $0.pathExtension == "jpg" }
  }

  func remove(_ id: UUID) {
    if updating?.source.recordID == id {
      task?.cancel()
      updating = nil
    }
    rendered[id] = nil
    try? FileManager.default.removeItem(at: directory(id))
  }

  func update(_ value: String?, for row: StoredAccount, using service: APIService, changed: @escaping () -> Void) {
    if let pending = updating, pending.instanceID != service.session.instanceID {
      task?.cancel()
      updating = nil
    }
    guard let source = value?.trimmingCharacters(in: .whitespacesAndNewlines), !source.isEmpty else {
      guard emptyAccount != row.id else { return }
      let hadImage = thumbnail(for: row) != nil
      remove(row.id)
      emptyAccount = row.id
      if hadImage { changed() }
      return
    }
    emptyAccount = nil
    let input = Source(recordID: row.id, loginID: row.loginID, digest: fingerprint(Data(source.utf8)))
    if updating?.source == input, updating?.instanceID == service.session.instanceID { return }
    task?.cancel()
    updating = nil
    let existing = thumbnail(for: row)
    if let ready = rendered[row.id], ready.source == input, ready.file == existing { return }
    let dir = directory(row.id)
    // 内嵌数据本身就能确定内容，重启后也可以在解码前命中。远程地址只能用下载后的内容命名。
    let embedded = AccountAvatar.isEmbeddedImage(source)
    let embeddedFile = embedded ? dir.appendingPathComponent("\(row.loginID)-inline-\(input.digest).jpg") : nil
    if let embeddedFile, existing == embeddedFile { return }
    if existing == nil {
      try? FileManager.default.removeItem(at: dir)
      if rendered.removeValue(forKey: row.id) != nil { changed() }
    }
    updating = (input, service.session.instanceID)
    task = Task { [weak self, weak service] in
      defer { if !Task.isCancelled { self?.updating = nil } }
      do {
        try Task.checkCancellation()
        let data: Data?
        if embedded {
          data = AccountAvatar.embeddedImageData(source)
        } else if let url = URL(string: source), let scheme = url.scheme?.lowercased(),
          ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty {
          guard let service, service.isValid else { return }
          do { data = try await service.fetchTopShelfImageResource(at: url).data }
          catch TopShelfImageError.invalidImage { data = nil }
        } else {
          data = nil
        }
        try Task.checkCancellation()
        let jpeg = await Task.detached(priority: .utility) { data.flatMap(Self.downsample) }.value
        guard !Task.isCancelled, let service, service.isValid,
          let current = service.sessionManager?.store.index.account(row.id),
          current.loginID == row.loginID, let self else { return }
        guard let jpeg else {
          remove(row.id)
          changed()
          return
        }
        let url = embeddedFile ?? dir.appendingPathComponent("\(row.loginID)-\(self.fingerprint(jpeg)).jpg")
        if thumbnail(for: row) != url {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          try jpeg.write(to: url, options: .atomic)
          for old in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            where old.lastPathComponent != url.lastPathComponent {
            try? FileManager.default.removeItem(at: old)
          }
        }
        rendered[row.id] = (input, url)
        changed()
      } catch {
        if !Task.isCancelled { Logger.warning("[Account] 头像缩略图暂不可用") }
      }
    }
  }

  nonisolated private static func downsample(_ data: Data) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 520,
      ] as CFDictionary) else { return nil }
    return UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
  }
}
