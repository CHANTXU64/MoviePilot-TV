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
    let id: UUID
    let label: String
    let canRemember: Bool
  }
  enum Input { case movieName, localFolder }
  struct Request: Identifiable {
    let id: UUID
    let options: [Option]
    let partial: Bool
    let host: DiscPicker.Host
    let input: Input?
    let canUseOriginal: Bool
    let feedback: String?
    let episodeNumber: Int?
    let playlist: Bool
  }
  struct Decision {
    let id: UUID?
    let remember: Bool
    var text: String?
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

  func choose(_ options: [Option], partial: Bool, host: DiscPicker.Host,
    input: Input? = nil, canUseOriginal: Bool = false, feedback: String? = nil, episodeNumber: Int? = nil,
    playlist: Bool = false) async throws -> Decision {
    try Task.checkCancellation()
    guard DiscInteraction.current != .silent else { throw DiscError.incompleteSearch }
    guard request == nil, !options.isEmpty || input != nil else { throw DiscError.missing }
    let id = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { reply in
        self.reply = reply
        decision = nil
        request = Request(id: id, options: options, partial: partial, host: host,
          input: input,
          canUseOriginal: canUseOriginal && DiscInteraction.current != .afterFailure, feedback: feedback, episodeNumber: episodeNumber, playlist: playlist)
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.finish(id, cancelled: true) }
    }
  }

  func pick(_ option: Option, remember: Bool, for id: UUID) {
    guard let request, request.id == id, request.options.contains(where: { $0.id == option.id }) else { return }
    decision = Decision(id: option.id, remember: remember && option.canRemember)
  }

  func useOriginal(_ id: UUID) {
    guard request?.id == id, request?.canUseOriginal == true else { return }
    decision = Decision(id: nil, remember: false, original: true)
  }

  func submit(_ raw: String, for id: UUID) {
    guard request?.id == id, request?.input != nil, let text = raw.nilIfBlank else { return }
    decision = Decision(id: nil, remember: false, text: text)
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
  @State private var inputText = ""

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
      if let number = request.episodeNumber {
        Text("选择第 \(number) 集的播放列表").font(.title2.bold())
        Text("无法确定对应的节目。选择合集会整段播放。").foregroundStyle(.secondary)
      } else if request.playlist {
        Text("选择蓝光播放列表").font(.title2.bold())
      } else {
        Text("选择蓝光原盘").font(.title2.bold())
        Text(request.options.isEmpty ? "未自动找到原盘，可以补充线索后重试。" : "请选择本次要看的原盘。每张盘分别记录续播位置。")
          .foregroundStyle(.secondary)
      }
      if let feedback = request.feedback { Text(feedback).foregroundStyle(.orange) }
      if request.partial, !request.options.isEmpty { Text("仅列出已核实的部分原盘").foregroundStyle(.secondary) }
      ScrollView {
        VStack(spacing: 24) {
          ForEach(request.options) { option in
            Button(option.label) {
              picker.pick(option, remember: false, for: request.id)
              close()
            }
            if option.canRemember {
              Button(request.episodeNumber == nil ? "播放并记住「\(option.label)」对应当前版本" : "播放并记住「\(option.label)」对应本集") {
                picker.pick(option, remember: true, for: request.id)
                close()
              }
            }
          }
          if request.canUseOriginal {
            Button("使用媒体服务器原版本播放") {
              picker.useOriginal(request.id)
              close()
            }
          }
          if let input = request.input {
            SheetTextField(title: input == .movieName ? "片名" : "目录",
              placeholder: input == .movieName ? "整理时的电影名称" : "MoviePilot 媒体库中的原盘目录", text: $inputText)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(input == .movieName ? "用这个片名重新查找" : "核对这个目录") {
              picker.submit(inputText, for: request.id)
              close()
            }
            .disabled(inputText.nilIfBlank == nil)
          }
          Button("取消", role: .cancel) { close() }
        }
        .padding(44)
      }
    }
    .frame(width: 800)
    .padding(60)
    .applySheetStyles()
    .onChange(of: request.id, initial: true) { inputText = "" }
    .onExitCommand { close() }
  }
}
