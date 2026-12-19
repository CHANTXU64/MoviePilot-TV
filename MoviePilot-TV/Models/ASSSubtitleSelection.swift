import Foundation

/// 当前字幕轨是否交给 libass 绘制。判定从播放器里抽出来，开关、模式、内外挂、仅强制和脚本头
/// 的组合可以直接列表测试；真正的资源创建仍由 `AetherPlayer` 完成。
nonisolated enum ASSSubtitleSelection {
  enum Decision: Equatable {
    case none
    case activate(trackID: Int, header: String)
  }

  static func decision(
    styleEnabled: Bool, mode: TrackSettings.Mode, track: PlayerTrack?, sidecarHeader: String?
  ) -> Decision {
    guard styleEnabled, mode != .off, let track, !track.isNativelyRenderedSubtitle else {
      return .none
    }
    // 内嵌轨的脚本头在轨道表里；外挂轨由引擎在解码完成后发布。
    let header = track.assHeader ?? (track.isExternal ? sidecarHeader : nil)
    // 外挂轨的 codec 只是文件和格式提示的标签（ExternalSubtitleTrack.codecName），引擎按内容解码。
    // 标签写错时以脚本头为准，否则真实 ASS 会被当成纯文字，原始事件行直接发到屏幕上。
    guard ASSSubtitleText.isASS(codec: track.codec) || header != nil else { return .none }
    // 「仅强制」只接受这条轨本身标了强制；完整 ASS 轨不像图片轨那样能按 cue 过滤。
    if mode == .forcedOnly, !track.isForced { return .none }
    guard let header, !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return .none
    }
    return .activate(trackID: track.id, header: header)
  }
}
