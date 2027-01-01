import SwiftUI

/// 播放界面底部的「媒体信息」显示当前视频、音轨、字幕和文件信息。
/// 面板右侧的按钮可切换简要和详细视图。详细视图还显示解码、输出、实时码率、丢帧、缓冲和内存，
/// 并根据播放路径和可用数据分别展示下载速度、本机传输、片源读取量和缓存情况。
@MainActor
struct MediaDetailsSupplement {
  static let title = "媒体信息"

  let displayTitle = MediaDetailsSupplement.title
  nonisolated let id: String

  init(itemID: String?) {
    id = "MediaDetails-\(itemID ?? "any")"
  }
}

extension MediaDetailsSupplement: @MainActor VideoPlayerSupplement {
  var body: some View {
    PlayerGlassPanel {
      MediaDetailsPanel()
    }
    .padding(.top, PlayerPanelLayout.tabGap)
    .edgePadding(.horizontal)
    .frame(maxWidth: .infinity, alignment: .topLeading)
    // 按钮在面板最右边，从任何一个标签按下键都能到。
    .focusSection()
  }
}

/// 显示期间每秒读一次媒体信息，视图撤下就停。
/// 换音轨、回前台重建时短暂保留原面板，清掉已失效的速率；换条目、换版本从头读。
private struct MediaDetailsPanel: View {
  @Environment(MediaSession.self) private var mediaSession
  @Environment(VideoPlayer.ViewState.self) private var viewState
  @State private var info: PlaybackMediaInfo?

  var body: some View {
    HStack(alignment: .center, spacing: 40) {
      Group {
        if let info {
          if viewState.showsDetailedMediaInfo {
            MediaDetailsFullContent(info: info)
          } else {
            MediaDetailsBriefContent(info: info)
          }
        } else {
          HStack(spacing: 20) {
            SizedProgressView(diameter: 32)
            Text("正在读取媒体信息…")
              .font(.callout)
              .foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
        }
      }
      .padding(.vertical, 8)
      // 与简介面板同高，切换标签、切换详细显示时面板底边不动。
      .frame(maxWidth: .infinity, minHeight: PlayerPanelLayout.infoPosterHeight, alignment: .topLeading)

      Button(viewState.showsDetailedMediaInfo ? "简要" : "详细") {
        viewState.showsDetailedMediaInfo.toggle()
      }
      .buttonStyle(.playerGlass)
      .fixedSize()
    }
    .padding(.horizontal, 20)
    .task(id: mediaSession.playbackItem.map(ObjectIdentifier.init)) {
      info = nil
      while !Task.isCancelled {
        let next = mediaSession.readMediaInfo() ?? info?.waitingForReadings
        if next != info { info = next }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
}

// MARK: - 简要

struct MediaDetailsBriefContent: View {
  struct Section: Identifiable, Equatable {
    let title: String
    let lines: [String]
    var id: String { title }

    /// 没有内容的一栏不显示。
    init?(_ title: String, _ lines: [String?]) {
      let lines = lines.compactMap { $0 }
      guard !lines.isEmpty else { return nil }
      self.title = title
      self.lines = lines
    }
  }

  let info: PlaybackMediaInfo

  static func sections(_ info: PlaybackMediaInfo) -> [Section] {
    [
      Section("视频", [info.video.title, info.video.size, info.video.codec, info.video.frameRate, info.video.bitrate]),
      // 声音输出只在详细里写，但放不出声音时简要也要说。
      Section(
        "音频",
        [
          info.audio?.format, info.audio?.isUnplayable == true ? info.audio?.output : nil, info.audio?.channels,
          info.audio?.name, info.audio?.bitrate,
        ]),
      Section("字幕", [info.subtitle?.name, info.subtitle?.format]),
      Section("文件", [info.container, info.fileSize, info.audioTracks, info.subtitleTracks]),
    ].compactMap { $0 }
  }

  var body: some View {
    HStack(alignment: .top, spacing: 40) {
      ForEach(Self.sections(info)) { section in
        VStack(alignment: .leading, spacing: 4) {
          Text(section.title)
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
          ForEach(Array(section.lines.enumerated()), id: \.offset) { index, line in
            Text(line)
              .font(index == 0 ? .callout : .caption)
              .fontWeight(index == 0 ? .semibold : .regular)
              .lineLimit(1)
          }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
      }
    }
  }
}

// MARK: - 详细

struct MediaDetailsFullContent: View {
  struct Row: Identifiable, Equatable {
    let title: String
    let value: String
    var id: String { title }

    /// `parts` 都读不到时不显示这一行。
    init?(_ title: String, _ parts: String?...) {
      let parts = parts.compactMap { $0 }
      guard !parts.isEmpty else { return nil }
      self.title = title
      value = parts.joined(separator: " · ")
    }
  }

  /// 视频一栏的字数差不多固定，多出来的宽度留给中间一栏的音轨名、字幕名和文件。
  private static let videoColumnWidth: CGFloat = 500
  /// 最右一栏的数值每秒在变，宽度固定，左边两栏才不会跟着动。放得下最长的「经 MoviePilot 中转」。
  private static let liveColumnWidth: CGFloat = 340

  let info: PlaybackMediaInfo

  static func videoRows(_ info: PlaybackMediaInfo) -> [Row] {
    [
      Row("视频", info.video.title, info.video.frameRate),
      Row("尺寸", info.video.size, info.video.scan),
      Row("编码", info.video.codec, info.video.bitrate),
      Row("解码", info.video.decoding),
      Row("格式转换", info.video.conversion),
      Row("画面输出", info.video.output, info.video.upscale),
      Row("丢帧", info.droppedFrames),
    ].compactMap { $0 }
  }

  static func audioRows(_ info: PlaybackMediaInfo) -> [Row] {
    [
      Row("音频", info.audio?.format, info.audio?.channels),
      Row("音轨", info.audio?.name, info.audio?.bitrate),
      Row("声音输出", info.audio?.output),
      Row("字幕", info.subtitle?.name, info.subtitle?.format),
      Row("文件", info.container, info.fileSize, info.audioTracks, info.subtitleTracks),
      Row("缓存", info.cacheSize, info.cacheHits),
    ].compactMap { $0 }
  }

  static func liveRows(_ info: PlaybackMediaInfo) -> [Row] {
    [
      Row("来源", info.source),
      Row("实时码率", info.bitrate),
      Row("下载速度", info.downloadSpeed),
      Row("本机传输", info.localThroughput),
      Row("片源读取", info.sourceBytes),
      Row("缓冲", info.buffered),
      Row("内存", info.memory),
    ].compactMap { $0 }
  }

  var body: some View {
    let video = Self.videoRows(info)
    let live = Self.liveRows(info)
    // 七行恰好用满简介海报高度，三栏用相同行距让文字基线对齐。
    let spacing: CGFloat = max(video.count, live.count) > 6 ? 0 : 4
    HStack(alignment: .top, spacing: 40) {
      column(video, spacing: spacing)
        .frame(width: Self.videoColumnWidth)
      column(Self.audioRows(info), spacing: spacing)
      column(live, spacing: spacing)
        .frame(width: Self.liveColumnWidth)
    }
    .font(.caption)
    .monospacedDigit()
  }

  private func column(_ rows: [Row], spacing: CGFloat) -> some View {
    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: spacing) {
      ForEach(rows) { row in
        GridRow {
          Text(row.title)
            .foregroundStyle(.secondary)
            .fixedSize()
          Text(row.value)
            .fontWeight(.medium)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
    // 与简要显示一样整栏读。不能加在 `GridRow` 上：那会落到每一格，标题和数值分开读。
    .accessibilityElement(children: .combine)
  }
}
