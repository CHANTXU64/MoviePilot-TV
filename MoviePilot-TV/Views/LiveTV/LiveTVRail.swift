// 改自 Sodalite：Sodalite/Player/PlayerViewModel+Live.swift（LiveRailBlock、LiveRailGeometry）、Player/UI/LiveTransportBar.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 位置一律用时刻表示，节目来自播放列表的节目单；去掉预览图、整刻钟的刻度和拖动时的读数。
// - 滑动用点播播放界面的 `SliderContainer`。

import SwiftUI

/// 直播进度条。它的长度是画面上那个节目的起止时间；没有节目单时是最近半小时。
/// 不能用「能倒回的那一段」当长度：它一直在变长，人没动，位置也会自己走。
nonisolated struct LiveTVRail: Equatable, Sendable {
  /// 直播最多往回留这么久。码率高或存储快满时，引擎实际留下的更少。
  static let window: TimeInterval = 30 * 60

  let start: Date
  let end: Date
  /// 以下都是在进度条上的位置，0 到 1。
  let playhead: Double
  /// 从这里开始才能看，更早的没有留下。
  let availableFrom: Double
  let liveEdge: Double

  /// `position` 是画面上的内容播出的时刻，`depth` 是能倒回多少秒。
  init(programs: [LiveTVProgram], position: Date, depth: TimeInterval, now: Date) {
    let program = programs.first { $0.isAiring(at: position) }
    let start = program?.start ?? now.addingTimeInterval(-Self.window)
    let end = program?.end ?? now
    func fraction(_ date: Date) -> Double {
      min(1, max(0, date.timeIntervalSince(start) / end.timeIntervalSince(start)))
    }
    self.start = start
    self.end = end
    playhead = fraction(position)
    availableFrom = fraction(now.addingTimeInterval(-depth))
    liveEdge = fraction(now)
  }

  func date(at fraction: Double) -> Date { start.addingTimeInterval(fraction * end.timeIntervalSince(start)) }
}

/// 四段：没有留下的最暗，看过的最亮，留下了还没看的半亮，还没播的和底色一样。
struct LiveTVRailStyle: SliderContainerStyle {
  let rail: LiveTVRail

  func makeBody(configuration: SliderContainerStyleConfiguration) -> some View {
    let isFocused = configuration.isFocused
    GeometryReader { geometry in
      let width = geometry.size.width
      let knob: CGFloat = isFocused ? 30 : 16
      ZStack(alignment: .leading) {
        ZStack(alignment: .leading) {
          Rectangle().fill(.white.opacity(0.22))
          segment(0, rail.availableFrom, width).fill(.black.opacity(0.5))
          segment(rail.playhead, rail.liveEdge, width).fill(.white.opacity(0.35))
          segment(rail.availableFrom, rail.playhead, width).fill(.white)
        }
        .frame(height: isFocused ? 14 : 8)
        .clipShape(Capsule())
        Capsule()
          .fill(.white)
          .frame(width: 4, height: 26)
          .offset(x: min(width - 4, width * rail.liveEdge))
        Circle()
          .fill(.white)
          .shadow(color: .black.opacity(0.5), radius: 5)
          .frame(width: knob, height: knob)
          .offset(x: width * rail.playhead - knob / 2)
      }
      .frame(maxHeight: .infinity)
    }
    .animation(.easeInOut(duration: 0.2), value: isFocused)
  }

  private func segment(_ from: Double, _ to: Double, _ width: CGFloat) -> some Shape {
    Rectangle().size(width: max(0, to - from) * width, height: 40).offset(x: from * width)
  }
}
