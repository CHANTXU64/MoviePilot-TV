import SwiftUI

/// 停掉之前要先问一句的两种录制。
enum LiveTVRecordingStop {
  case program(LiveTVRecording)
  case series(LiveTVSeriesRule)
}

/// 一个节目的录制按钮。节目单的长按菜单、节目详情和播放界面共用，叫法和图标都一样。
@MainActor
struct LiveTVRecordAction: Identifiable {
  let title: String
  let systemImage: String
  let loadingTitle: String
  let isLoading: Bool
  /// 不为 nil 时先确认再停。
  let stop: LiveTVRecordingStop?
  private let toggle: () -> Void

  var id: String { loadingTitle }

  func perform(onStop: (LiveTVRecordingStop) -> Void) {
    if let stop { onStop(stop) } else { toggle() }
  }

  /// 来源不能录制，或者节目已经播完时没有按钮。
  static func actions(
    for program: LiveTVProgram?, on channel: LiveTVChannel, recordings: LiveTVRecordings?
  ) -> [LiveTVRecordAction] {
    guard let recordings, let program, program.end > Date() else { return [] }
    let isOn = recordings.isRecording(program, on: channel)
    let current = recordings.recording(of: program, on: channel)
    let inProgress = isOn && current?.status == .recording ? current : nil
    var actions = [
      LiveTVRecordAction(
        title: inProgress != nil ? "停止录制" : isOn ? "取消录制" : "录制",
        systemImage: isOn ? AppSymbol.stopRecording : AppSymbol.record, loadingTitle: "正在更新录制",
        isLoading: recordings.isChanging(program, on: channel), stop: inProgress.map { .program($0) },
        toggle: { recordings.toggle(program, on: channel) })
    ]
    if LiveTVSeriesTitle.isEpisode(program) {
      let isOn = recordings.isRecordingSeries(program, on: channel)
      let rule = isOn ? recordings.rule(for: program, on: channel) : nil
      actions.append(
        LiveTVRecordAction(
          title: isOn ? "取消录制整部剧" : "录制整部剧",
          systemImage: isOn ? AppSymbol.stopRecordingSeries : AppSymbol.recordSeries, loadingTitle: "正在更新整剧录制",
          isLoading: recordings.isChangingSeries(program, on: channel), stop: rule.map { .series($0) },
          toggle: { recordings.toggleSeries(program, on: channel) }))
    }
    return actions
  }
}

extension View {
  /// 停止录制、取消整部剧前的确认，以及录制操作失败的提示。页面自己会提示失败时关掉 `showsFailure`。
  func liveTVRecordingAlerts(
    _ recordings: LiveTVRecordings?, stopping: Binding<LiveTVRecordingStop?>, showsFailure: Bool = true
  ) -> some View {
    modifier(LiveTVRecordingAlerts(recordings: recordings, stopping: stopping, showsFailure: showsFailure))
  }
}

private struct LiveTVRecordingAlerts: ViewModifier {
  let recordings: LiveTVRecordings?
  @Binding var stopping: LiveTVRecordingStop?
  let showsFailure: Bool

  private var recording: LiveTVRecording? { if case .program(let recording) = stopping { recording } else { nil } }
  private var rule: LiveTVSeriesRule? { if case .series(let rule) = stopping { rule } else { nil } }

  func body(content: Content) -> some View {
    content
      .alert("停止录制？", isPresented: isPresented(recording), presenting: recording) { recording in
        Button("停止", role: .destructive) { recordings?.cancel(recording) }
        Button("继续录制", role: .cancel) {}
      } message: { _ in
        Text("已经录下的部分会保留在「录像」里。")
      }
      .alert("取消整部剧的录制？", isPresented: isPresented(rule), presenting: rule) { rule in
        Button("取消整剧录制", role: .destructive) { recordings?.cancel(rule) }
        Button("继续录制", role: .cancel) {}
      } message: { rule in
        Text("“\(rule.title)”还没开录的各集会一起取消，已经录下的会保留。")
      }
      .alert(
        "操作没有成功",
        isPresented: Binding(
          get: { showsFailure && recordings?.changeError != nil }, set: { if !$0 { recordings?.changeError = nil } })
      ) {
        Button("好", role: .cancel) {}
      } message: {
        Text(recordings?.changeError ?? "")
      }
  }

  private func isPresented<Target>(_ target: Target?) -> Binding<Bool> {
    Binding(get: { target != nil }, set: { if !$0 { stopping = nil } })
  }
}
