import Combine
import SwiftUI

@MainActor
final class DiscPicker: ObservableObject {
  nonisolated deinit {}

  enum Host { case player, interruption }

  struct Option: Identifiable {
    let id: UUID
    let label: String
    let canRemember: Bool
  }
  struct Request: Identifiable {
    let id: UUID
    let options: [Option]
    let partial: Bool
    let host: DiscPicker.Host
    let canSearchMore: Bool
    let searchedMore: Bool
  }
  struct Decision {
    let id: UUID?
    let remember: Bool
  }
  @Published private(set) var request: Request?
  private var reply: CheckedContinuation<Decision, Error>?
  private var decision: Decision?

  func choose(_ options: [Option], partial: Bool, host: DiscPicker.Host,
    canSearchMore: Bool = false, searchedMore: Bool = false) async throws -> Decision {
    try Task.checkCancellation()
    guard request == nil, !options.isEmpty else { throw DiscError.missing }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        self.reply = reply
        decision = nil
        request = Request(id: id, options: options, partial: partial, host: host,
          canSearchMore: canSearchMore, searchedMore: searchedMore)
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.finish(id, cancelled: true) }
    }
  }

  func pick(_ option: Option, remember: Bool, for id: UUID) {
    guard let request, request.id == id, request.options.contains(where: { $0.id == option.id }) else { return }
    decision = Decision(id: option.id, remember: remember && option.canRemember)
  }

  func searchMore(_ id: UUID) {
    guard request?.id == id, request?.canSearchMore == true else { return }
    decision = Decision(id: nil, remember: false)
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
        presentingID = next.id
        presented = next
      }
      .sheet(item: $presented, onDismiss: {
        if let id = presentingID { picker.finish(id) }
        presentingID = nil
      }) { request in
        choices(request) { presented = nil }
      }
  }

  private func choices(_ request: DiscPicker.Request, close: @escaping () -> Void) -> some View {
    VStack(spacing: 24) {
      Text("选择蓝光原盘").font(.title2.bold())
      Text("仅播放本次选择的原盘。无法确认进度归属时，将从头播放并且不保存进度。")
        .foregroundStyle(.secondary)
      if request.partial { Text("仅列出已核实的部分原盘").foregroundStyle(.secondary) }
      if request.searchedMore { Text("未找到其他符合条件的原盘").foregroundStyle(.secondary) }
      ScrollView {
        VStack(spacing: 24) {
          ForEach(request.options) { option in
            Button(option.label) {
              picker.pick(option, remember: false, for: request.id)
              close()
            }
            if option.canRemember {
              Button("播放并记住「\(option.label)」对应当前版本") {
                picker.pick(option, remember: true, for: request.id)
                close()
              }
            }
          }
          if request.canSearchMore {
            Button("通过 NFO 查找更多原盘", systemImage: "magnifyingglass") {
              picker.searchMore(request.id)
              close()
            }
          }
          Button("取消", role: .cancel) { close() }
        }
        .padding(44)
      }
    }
    .padding(60)
    .onExitCommand { close() }
  }
}
