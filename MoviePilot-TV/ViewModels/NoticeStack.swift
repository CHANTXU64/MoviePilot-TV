import Combine
import Foundation

/// 右上角正在显示的提示。新的在最上面，各自到时间各自消失；普通页面和播放器各有一份。
@MainActor
final class NoticeStack: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct Notice: Identifiable {
    let id = UUID()
    let message: String
    let type: NotificationType
  }

  /// 再多就挡画面了，来第三条时去掉最旧的。
  static let limit = 2

  @Published private(set) var notices: [Notice] = []
  private var timers: [UUID: Task<Void, Never>] = [:]

  /// 不给 `duration` 时按字数和类型停留。正在显示的同一句话不重复出现，只重新计时。
  func present(_ message: String, type: NotificationType, duration: TimeInterval? = nil) {
    let notice = notices.first { $0.message == message && $0.type == type } ?? Notice(message: message, type: type)
    if !notices.contains(where: { $0.id == notice.id }) {
      notices = [notice] + notices.prefix(Self.limit - 1)
    }
    NoticeStyle.announce(message)

    timers[notice.id]?.cancel()
    let duration = duration ?? NoticeStyle.duration(for: message, type: type)
    timers[notice.id] = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(duration)) } catch { return }
      self?.expire(notice.id)
    }
  }

  func clear() {
    timers.values.forEach { $0.cancel() }
    timers = [:]
    notices = []
  }

  private func expire(_ id: UUID) {
    timers[id] = nil
    notices.removeAll { $0.id == id }
  }
}
