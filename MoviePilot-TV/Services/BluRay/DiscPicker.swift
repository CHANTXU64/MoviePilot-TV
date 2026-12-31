import Combine
import SwiftUI

/// 自动恢复沿用整个查找任务的交互策略，子目录和节目选择也遵守同一个约束。
nonisolated enum DiscInteraction: Sendable {
  case normal, silent, afterFailure
  @TaskLocal static var current: DiscInteraction = .normal
}

@MainActor
final class DiscPicker: ObservableObject {
  nonisolated deinit {}

  enum Host { case player, interruption }

  struct Option: Identifiable {
    let id = UUID()
    let title: String
    var detail: String?
    /// 选中后记住，下次播放直接沿用。
    var remembers = false
  }
  struct Request: Identifiable {
    let id: UUID
    /// 片名或剧名。
    let work: String?
    let options: [Option]
    let partial: Bool
    let host: DiscPicker.Host
    let canUseOriginal: Bool
    let feedback: String?
    let episodeNumber: Int?
    /// 选的是盘里的标题，不是盘。
    let playlist: Bool
  }
  struct Decision {
    let id: UUID?
    var original = false
  }
  @Published private(set) var request: Request?
  @Published private(set) var reading = false

  func whileReading<T>(_ load: () async throws -> T) async rethrows -> T {
    reading = true
    defer { reading = false }
    return try await load()
  }
  private var reply: CheckedContinuation<Decision, Error>?
  private var decision: Decision?

  func choose(_ options: [Option], work: String?, partial: Bool, host: DiscPicker.Host,
    canUseOriginal: Bool = false, feedback: String? = nil, episodeNumber: Int? = nil,
    playlist: Bool = false) async throws -> Decision {
    try Task.checkCancellation()
    guard DiscInteraction.current != .silent else { throw DiscError.incompleteSearch }
    guard request == nil, !options.isEmpty else { throw DiscError.missing }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        self.reply = reply
        decision = nil
        request = Request(id: id, work: work?.nilIfBlank, options: options, partial: partial, host: host,
          canUseOriginal: canUseOriginal && DiscInteraction.current != .afterFailure, feedback: feedback, episodeNumber: episodeNumber, playlist: playlist)
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.finish(id, cancelled: true) }
    }
  }

  func pick(_ option: Option, for id: UUID) {
    guard let request, request.id == id, request.options.contains(where: { $0.id == option.id }) else { return }
    decision = Decision(id: option.id)
  }

  func useOriginal(_ id: UUID) {
    guard request?.id == id, request?.canUseOriginal == true else { return }
    decision = Decision(id: nil, original: true)
  }

  func finish(_ id: UUID, cancelled: Bool = false) {
    guard request?.id == id else { return }
    let answer = decision
    let waiting = reply
    decision = nil
    reply = nil
    request = nil
    if let answer, !cancelled { waiting?.resume(returning: answer) }
    else { waiting?.resume(throwing: CancellationError()) }
  }
}

struct DiscPickerHost: ViewModifier {
  @ObservedObject var picker: DiscPicker
  let host: DiscPicker.Host
  @State private var presented: DiscPicker.Request?
  @State private var presentingID: UUID?

  func body(content: Content) -> some View {
    if host == .interruption {
      if let request = picker.request, request.host == host {
        choices(request) { picker.finish(request.id) }
          .interactiveDismissDisabled()
      } else {
        content
      }
    } else {
      modal(content)
    }
  }

  private func modal(_ content: Content) -> some View {
    content
      .onChange(of: picker.request?.id, initial: true) {
        guard let next = picker.request, next.host == host else {
          presented = nil
          return
        }
        if presentingID == nil {
          presentingID = next.id
          presented = next
        } else if presentingID != next.id {
          // 旧面板退场后再接下一张，避免它的 onDismiss 结束新请求。
          presented = nil
        }
      }
      .sheet(item: $presented, onDismiss: {
        if let id = presentingID { picker.finish(id) }
        presentingID = nil
        if let next = picker.request, next.host == host {
          presentingID = next.id
          presented = next
        }
      }) { request in
        choices(request) { presented = nil }
      }
  }

  private func choices(_ request: DiscPicker.Request, close: @escaping () -> Void) -> some View {
    VStack(spacing: 24) {
      Text(request.heading).font(.title2.bold())
      if let work = request.work { Text(work).font(.headline) }
      if let note = request.note {
        Text(note).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
      ScrollView {
        VStack(spacing: 24) {
          ForEach(request.options) { option in
            Button {
              picker.pick(option, for: request.id)
              close()
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(option.title)
                if let detail = option.detail {
                  Text(detail).font(.caption).foregroundStyle(.secondary)
                }
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              .monospacedDigit()
            }
          }
          if request.canUseOriginal {
            Button {
              picker.useOriginal(request.id)
              close()
            } label: {
              Text("播放媒体库里的版本").frame(maxWidth: .infinity)
            }
          }
          Button(role: .cancel) { close() } label: { Text("取消").frame(maxWidth: .infinity) }
        }
        .padding(44)
      }
      if let feedback = request.feedback ?? (request.partial ? "有些目录没读到，可能还有别的盘。" : nil) {
        Text(feedback).font(.caption).foregroundStyle(.secondary)
      }
    }
    .frame(width: 800)
    .padding(60)
    .applySheetStyles()
    .onExitCommand { close() }
  }
}

private extension DiscPicker.Request {
  var heading: String {
    guard playlist else { return "选择蓝光原盘" }
    return episodeNumber.map { "选择第 \($0) 集的标题" } ?? "选择标题"
  }

  var note: String? {
    guard playlist, episodeNumber != nil else { return nil }
    return "没能确定盘里哪个标题是这一集，可以按片长选。选合集会整段播放。"
  }
}
