import SwiftUI

/// 一个频道播过的节目，新的在前，点一下从头看。
struct LiveTVReplayView: View {
  let store: LiveTVStore
  let channel: LiveTVChannel
  let isActive: Bool

  @EnvironmentObject private var apiService: APIService
  @Environment(\.playbackFocusHandoff) private var playbackFocusHandoff
  @State private var focusOwnerID = UUID()
  @State private var focusRestore = PlaybackFocusRestore<String>()
  @FocusState private var focusedID: String?
  @State private var chosenDay: Date?

  var body: some View {
    let days = days
    let day = days.first { $0.date == chosenDay } ?? days.first
    Group {
      if let day {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 15) {
            Text(channel.name).font(.title3.weight(.semibold))
            if days.count > 1 {
              Picker("日期", selection: Binding(get: { day.date }, set: { chosenDay = $0 })) {
                ForEach(days, id: \.date) { Text(LiveTVTimeText.day($0.date)).tag($0.date) }
              }
              .pickerStyle(.segmented)
              .padding(.bottom, 20)
            }
            ForEach(day.programs, id: \.start) { program in
              if program.start == day.programs.first?.start {
                row(program).claimsInitialFocus()
              } else {
                row(program)
              }
            }
          }
        }
        .scrollClipDisabled()
        .background(focusReturn(day.programs.map(id)))
      } else {
        EmptyDataView(
          title: "没有可以回看的节目", systemImage: AppSymbol.replay, description: "节目单里没有这个频道播过的节目")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AppBackground())
    .providesInitialFocusClaim()
  }

  private struct Day {
    let date: Date
    let programs: [LiveTVProgram]
  }

  private var days: [Day] {
    guard let rule = channel.replay?.rule else { return [] }
    let now = Date()
    let programs = (store.programs[channel.id] ?? []).filter { rule.covers($0, at: now) }
    return Dictionary(grouping: programs) { Calendar.current.startOfDay(for: $0.start) }
      .map { Day(date: $0.key, programs: $0.value.reversed()) }
      .sorted { $0.date > $1.date }
  }

  private func row(_ program: LiveTVProgram) -> some View {
    let time = "\(LiveTVTimeText.clock(program.start))–\(LiveTVTimeText.clock(program.end))"
    return ActionRow(
      actions: [ActionDescriptor(id: "play", title: "播放", icon: AppSymbol.play) { play(program) }],
      onTap: { play(program) }
    ) { _ in
      HStack(spacing: 32) {
        Text(time).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 8) {
          Text(program.title).font(.headline)
          if let subtitle = program.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
        Spacer(minLength: 24)
        if program.isAiring(at: Date()) { Text("正在播出").font(.caption).foregroundStyle(.secondary) }
      }
      .lineLimit(1)
      .padding()
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .focused($focusedID, equals: id(program))
  }

  private func id(_ program: LiveTVProgram) -> String {
    "replay\u{1F}\(channel.id)\u{1F}\(Int(program.start.timeIntervalSince1970))"
  }

  private func play(_ program: LiveTVProgram) {
    let coordinator = apiService.sessionScope.playbackCoordinator
    let id = id(program)
    playbackFocusHandoff.play(returningTo: .homeMedia(ownerID: focusOwnerID, itemID: id), on: coordinator) {
      coordinator.play(liveTVFile: id) { try LiveTVFile.replay(of: program, on: channel, id: id) }
    }
  }

  private func focusReturn(_ ids: [String]) -> some View {
    Color.clear.playbackFocusReturn(
      $focusRestore, focused: focusedID, focus: $focusedID, isEnabled: isActive, canRestore: { ids.contains($0) },
      match: { target in
        guard case .homeMedia(let owner, let id) = target, owner == focusOwnerID else { return nil }
        return id
      })
  }
}
