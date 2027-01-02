import SwiftUI

/// 屏幕底部的频道和节目。换台时只看信息，按确认键呼出时上面多一排按钮，下面多一条进度条。
/// 字和进度条直接画在画面上，不垫底板，只把画面底部压暗，亮画面上也看得清。
struct LiveTVPlayerControls: View {
  let model: LiveTVPlayerModel

  private enum Control: Hashable { case channels, favorite, stream, audio, live, timeline }
  @FocusState private var focused: Control?

  var body: some View {
    VStack(alignment: .leading, spacing: 36) {
      if model.overlay == .controls {
        buttons.focusSection().transition(.opacity)
      }
      TimelineView(.periodic(from: .now, by: model.overlay == .controls ? 1 : 30)) { context in
        let position = model.pendingChannel == nil ? model.position(at: context.date) : context.date
        VStack(spacing: 24) {
          info(now: context.date, position: position)
          if model.overlay == .controls { timeline(now: context.date, position: position) }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    .padding(.horizontal, ViewLayout.horizontalSafeInset)
    .padding(.bottom, ViewLayout.platformDefault.edgePadding)
    .background(alignment: .bottom) {
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0), .init(color: .black.opacity(0.5), location: 0.45),
          .init(color: .black.opacity(0.8), location: 1),
        ], startPoint: .top, endPoint: .bottom
      )
      .frame(height: model.overlay == .controls ? 520 : 380)
    }
    .ignoresSafeArea()
    .defaultFocus($focused, .timeline)
    .onChange(of: focused) { _, item in
      model.controlsFocusDidChange(isOnControls: item != nil, isOnTimeline: item == .timeline)
    }
  }

  // MARK: 频道和节目

  /// `position` 是画面上的内容播出的时刻，倒退之后显示那时的节目。
  private func info(now: Date, position: Date) -> some View {
    let channel = model.displayedChannel
    let store = model.guide.store
    let program = store.program(on: channel.id, at: position)
    let next = store.nextProgram(on: channel.id, after: position)
    return HStack(spacing: 32) {
      if model.zapDirection != 0 {
        Image(systemName: model.zapDirection > 0 ? AppSymbol.sortAscending : AppSymbol.sortDescending)
          .font(.title3.weight(.bold))
      }
      LiveTVLogo(url: channel.logo, size: CGSize(width: 176, height: 110), name: channel.name)
      VStack(alignment: .leading, spacing: 8) {
        Text(channel.name).font(.headline).lineLimit(1)
        Text(program?.title ?? "暂无节目信息").font(.body).lineLimit(1)
        HStack(spacing: 20) {
          if let program { Text(LiveTVTimeText.range(program, now: now)).monospacedDigit() }
          if model.overlay == .controls {
            status(behind: now.timeIntervalSince(position))
          } else if let program {
            LiveTVProgressBar(program: program, now: position).frame(width: 280)
          }
        }
        .font(.caption)
      }
      Spacer(minLength: 24)
      if let next {
        VStack(alignment: .trailing, spacing: 8) {
          Text("接下来").font(.caption)
          Text(next.title).font(.callout).lineLimit(1)
          Text(LiveTVTimeText.range(next, now: now)).font(.caption).monospacedDigit()
        }
        .frame(maxWidth: 480, alignment: .trailing)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .playerOverlayText()
    .accessibilityElement(children: .combine)
  }

  private func status(behind: TimeInterval) -> some View {
    HStack(spacing: 12) {
      if model.isPaused { Image(systemName: AppSymbol.playbackPaused).accessibilityLabel("已暂停") }
      if behind >= 1 {
        Text("比直播晚 \(Duration.seconds(behind).formatted(.time(pattern: .minuteSecond)))").monospacedDigit()
      } else {
        Text("直播")
          .fontWeight(.semibold)
          .padding(.horizontal, 12)
          .padding(.vertical, 2)
          .background(.red, in: Capsule())
      }
    }
  }

  private func timeline(now: Date, position: Date) -> some View {
    let rail = LiveTVRail(
      programs: model.guide.store.programs[model.channel.id] ?? [], position: position,
      depth: model.timeshift?.depth ?? 0, now: now)
    return VStack(spacing: 10) {
      // 和点播一样，暂停后才能用手指滑动。
      SliderContainer(
        value: Binding(get: { rail.playhead * 100 }, set: { model.seek(to: rail.date(at: $0 / 100)) }), total: 100,
        isScrollingEnabled: model.isPaused && model.timeshift != nil
      )
      .sliderContainerStyle(LiveTVRailStyle(rail: rail))
      .frame(height: 14)
      .focused($focused, equals: .timeline)
      .accessibilityLabel("直播进度")
      HStack {
        Text(LiveTVTimeText.clock(rail.start))
        Spacer()
        // 倒不回去时说明原因。
        if let hint = model.hint { Text(hint) }
        Spacer()
        Text(LiveTVTimeText.clock(rail.end))
      }
      .font(.caption.weight(.medium))
      .monospacedDigit()
      .playerOverlayText()
    }
  }

  // MARK: 按钮

  private var buttons: some View {
    let channel = model.channel
    let favorites = model.guide.favorites
    let isFavorite = favorites.contains(channel)
    return HStack(spacing: 24) {
      Button("频道列表", systemImage: AppSymbol.channelList) { model.show(.channels) }
        .focused($focused, equals: .channels)
      Button(
        isFavorite ? "取消收藏" : "收藏", systemImage: isFavorite ? AppSymbol.unfavorite : AppSymbol.favorite
      ) { favorites.toggle(channel) }
        .focused($focused, equals: .favorite)
      if channel.streams.count > 1 {
        Menu {
          Picker("线路", selection: Binding(get: { model.streamIndex }, set: model.selectStream)) {
            ForEach(channel.streams.indices, id: \.self) { Text(channel.streamTitle(at: $0)).tag($0) }
          }
        } label: {
          Label(channel.streamTitle(at: model.streamIndex), systemImage: AppSymbol.liveStream)
        }
        .buttonStyle(PlayerGlassCapsuleButtonStyle(isFocused: focused == .stream))
        .focused($focused, equals: .stream)
      }
      if model.audioTracks.count > 1 {
        Menu {
          Picker(
            "音轨", selection: Binding(get: { model.selectedAudioID }, set: { if let id = $0 { model.selectAudio(id) } })
          ) {
            ForEach(model.audioTracks) { Text($0.title).tag(Optional($0.id)) }
          }
        } label: {
          Label("音轨", systemImage: AppSymbol.audioTrack)
        }
        .buttonStyle(PlayerGlassCapsuleButtonStyle(isFocused: focused == .audio))
        .focused($focused, equals: .audio)
      }
      Spacer()
      if model.isBehindLive {
        Button("回到直播", systemImage: AppSymbol.returnToLive) {
          // 回到直播后这个按钮就没有了，焦点先回进度条。
          focused = .timeline
          model.returnToLive()
        }
        .focused($focused, equals: .live)
      }
    }
    .menuStyle(.button)
    .buttonStyle(.playerGlass)
  }
}
