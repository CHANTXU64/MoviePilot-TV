// 改自 Sodalite：Sodalite/Player/PlayerViewModel+Live.swift（LiveRailBlock、LiveRailGeometry）、Player/UI/LiveTransportBar.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 位置一律用时刻表示，节目来自播放列表的节目单；去掉预览图、整刻钟的刻度和拖动时的读数。
// - 滑动用点播播放界面的 `SliderContainer`，外观也和它一样。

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

/// 进度条的外观和点播一样。只有能看的部分是亮的：看过的最亮，倒退后还没看到的半亮；更早的退不回去，和底色一样。
struct LiveTVRailTrack: View {
  let rail: LiveTVRail

  var body: some View {
    // 亮的部分画在玻璃上面：画在玻璃里面会被冲淡，看不出能退到哪。
    Capsule()
      .fill(.primary.opacity(0.14))
      .playerGlass(in: Capsule())
      .overlay {
        GeometryReader { geometry in
          let width = geometry.size.width
          ZStack(alignment: .leading) {
            segment(rail.playhead, rail.liveEdge, width).fill(.white.opacity(0.4))
            segment(rail.availableFrom, rail.playhead, width).fill(.white)
            Rectangle()
              .fill(.white)
              .frame(width: 6)
              .offset(x: min(width - 6, max(0, width * rail.playhead - 3)))
          }
        }
        .clipShape(Capsule())
      }
      .overlay { Capsule().strokeBorder(.primary.opacity(0.22), lineWidth: 0.5) }
  }

  private func segment(_ from: Double, _ to: Double, _ width: CGFloat) -> some Shape {
    Rectangle().size(width: max(0, to - from) * width, height: 40).offset(x: from * width)
  }
}

struct LiveTVRailStyle: SliderContainerStyle {
  let rail: LiveTVRail

  func makeBody(configuration: SliderContainerStyleConfiguration) -> some View {
    LiveTVRailTrack(rail: rail)
      .opacity(configuration.isFocused ? 1 : 0.7)
      .animation(.easeInOut(duration: 0.2), value: configuration.isFocused)
  }
}
