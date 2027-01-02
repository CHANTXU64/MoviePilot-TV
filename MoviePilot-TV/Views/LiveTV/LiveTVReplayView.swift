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
  /// 向服务器要来的节目。播放列表的直接用节目单里的。
  @State private var loaded: [LiveTVProgram]?
  @State private var loadError: String?
  @State private var retry = 0

  private var isFromServer: Bool { channel.replay?.rule.isFromServer == true }
  private var programs: [LiveTVProgram]? { isFromServer ? loaded : store.programs[channel.id] ?? [] }

  var body: some View {
    let days = days(in: programs ?? [])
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
      } else if let loadError {
        EmptyDataView(
          title: "没有载入节目", systemImage: AppSymbol.warning, description: loadError, actionTitle: "重试",
          action: {
            guard self.loadError != nil else { return }
            self.loadError = nil
            retry += 1
          })
      } else if programs == nil {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).focusable().focusEffectDisabled()
      } else {
        EmptyDataView(
          title: "没有可以回看的节目", systemImage: AppSymbol.replay, description: "节目单里没有这个频道播过的节目")
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(AppBackground())
    .background(focusReturn(day?.programs.map(id) ?? []))
    .providesInitialFocusClaim()
    .task(id: isActive ? retry : nil) {
      if isActive, isFromServer, loaded == nil { await load() }
    }
  }

  private func load() async {
    loadError = nil
    do {
      let programs = try await store.replayPrograms(on: channel)
      try Task.checkCancellation()
      loaded = programs
      // 刚才焦点在转圈上，节目出来后移到第一行。
      if isActive, let first = days(in: programs).first?.programs.first {
        $focusRestore.requestFocusRestore(to: id(first))
      }
    } catch {
      if !Task.isCancelled { loadError = LiveTVSourceError.message(for: error) }
    }
  }

  private struct Day {
    let date: Date
    let programs: [LiveTVProgram]
  }

  private func days(in programs: [LiveTVProgram]) -> [Day] {
    guard let rule = channel.replay?.rule else { return [] }
    let now = Date()
    var seen = Set<Date>()
    let available = programs.filter { rule.covers($0, at: now) && seen.insert($0.start).inserted }
    return Dictionary(grouping: available) { Calendar.current.startOfDay(for: $0.start) }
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
      coordinator.play(liveTVFile: id) { [store] in try store.openReplay(of: program, on: channel, id: id) }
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
