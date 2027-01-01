import AetherEngine
import Foundation

extension PlaybackPayload {
  /// 只有 Emby 明确声明的本地文件能把流表和实际播放地址对应起来。
  func verifiedMKV(_ source: ServerMediaSource?) -> ServerMediaSource? {
    guard let source, case .url(_, let verifiedID?) = media, verifiedID == source.id,
      !source.isRemote, !source.droppedMediaStreams, source.container?.lowercased() == "mkv",
      discTitle == nil, externalSubtitles.isEmpty,
      source.streams.contains(where: { $0.type == "video" }),
      source.streams.contains(where: { $0.type == "audio" }),
      source.streams.allSatisfy({ !$0.isExternal && ["video", "audio", "subtitle", "attachment"].contains($0.type ?? "") }),
      source.streams.compactMap(\.index).sorted() == Array(source.streams.indices)
    else { return nil }
    return source
  }
}

/// 复用开流返回的探测结果，不预读地址。图片字幕可能只读到轨道编号而没有画布尺寸。
struct PlaybackProbe {
  private let video: ServerMediaSource.Video
  private let tracks: [ServerTrack]

  init?(payload: PlaybackPayload, selection: TrackSelectionPolicy, options: LoadOptions, airPlayActive: Bool) {
    // 切屏和 AirPlay 的原生起播恢复只在自动播放的 load 里执行，不能先暂停挂载再 play。
    guard options.vodStartsPromptly, !options.isLive, options.probesize == nil, options.maxAnalyzeDuration == nil,
      !options.matchContentEnabled, !airPlayActive, !selection.probesDiscImage,
      !payload.checksSTRMRedirects, payload.otherVersionSizes.isEmpty, payload.headers.isEmpty,
      let scheme = payload.url?.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let source = payload.verifiedMKV(selection.source), !source.discHint.link, !source.isBluRayFolder,
      source.dynamicRange == .sdr, source.supportsDirectPlay != false, (source.fileSize ?? 0) > 50 * 1024 * 1024,
      source.streams.count(where: { $0.type == "video" }) == 1,
      let video = source.video, let codec = video.codec?.lowercased(), ["h264", "hevc", "av1"].contains(codec),
      (video.width ?? 0) > 0, (video.height ?? 0) > 0 else { return nil }
    for kind in [ServerTrack.Kind.audio, .subtitle] {
      let indices = source.streams.filter { $0.type == (kind == .audio ? "audio" : "subtitle") }.compactMap(\.index)
      let matching = source.tracks.filter { $0.kind == kind }
      guard matching.count == indices.count, matching.compactMap(\.serverStreamIndex).sorted() == indices.sorted(),
        matching.allSatisfy({ track in
          guard !track.isExternal, let codec = track.codec?.nilIfBlank else { return false }
          return kind == .audio || ["srt", "vtt", "ass"].contains(TrackFeatures.codec(codec))
        }) else { return nil }
    }
    self.video = video
    tracks = source.tracks
  }

  private func complete(_ probe: SourceProbe?, audioIndex: Int32?, sourceRate: Double?) -> Bool {
    // SourceProbe 只给出吸附到标准帧率的值，非标准声明还要看当前文件的原始或实测帧率。
    guard let probe, !probe.isLive, probe.videoFormat == .sdr, !probe.isDolbyVision,
      probe.durationSeconds.isFinite, probe.durationSeconds > 0,
      let fps = probe.videoFrameRate ?? sourceRate, fps.isFinite, fps > 0, probe.videoCodecID != 0,
      probe.videoCodecName?.lowercased() == video.codec?.lowercased(),
      Int(probe.videoWidth) == video.width, Int(probe.videoHeight) == video.height,
      probe.audioTracks.count + probe.subtitleTracks.count == tracks.count,
      probe.audioTracks.allSatisfy({ $0.channels > 0 && $0.sampleRate > 0 && !$0.codec.isEmpty }),
      audioIndex.map({ index in probe.audioTracks.contains { $0.id == Int(index) } }) ?? true else { return false }
    return tracks.allSatisfy { expected in
      let actual = expected.kind == .audio ? probe.audioTracks : probe.subtitleTracks
      guard let track = actual.first(where: { !$0.isExternal && $0.id == expected.serverStreamIndex }),
        let codec = expected.codec, TrackFeatures.codec(track.codec) == TrackFeatures.codec(codec) else { return false }
      if expected.kind == .audio { return expected.channels.map { $0 == track.channels } ?? true }
      return TrackFeatures.codec(track.codec) != "ass" || track.assHeader?.nilIfBlank != nil
    }
  }

  private func incompleteOpen(_ error: Error, info: PlaybackErrorInfo?) -> Bool {
    guard let info, info.kind == .sourceOpenFailed else { return false }
    guard let native = error as? HLSVideoEngine.HLSVideoEngineError else { return info.ffmpegErrorCode == -1 }
    switch native {
    case .zeroDuration, .noVideoStream: return true
    case .openFailed(let reason):
      // AetherEngine 8.0 的 URL 二次打开只保留 DemuxerError.description。
      // 仅匹配流信息探测的 -1，不能重试打开地址或读取数据的错误。
      return reason == "Demuxer: stream info failed (-1)"
        || (reason.hasPrefix("Demuxer: stream info failed (") && reason.hasSuffix(" (-1))"))
    default: return false
    }
  }

  /// 两次打开共享同一载入任务、起点和选轨。只有通过核对或完整打开后才能放行播放。
  func open(
    options: LoadOptions, audioIndex: Int32?, failure: () -> PlaybackErrorInfo?, log: PlaybackDiagnostics.Log,
    sourceRate: () -> Double? = { nil }, beforeReopen: (inout LoadOptions) -> Void = { _ in },
    load: (LoadOptions) async throws -> SourceProbe?
  ) async throws {
    var limited = options
    limited.autoplay = false
    // 限制 FFmpeg 查找流信息时读的字节和媒体时长，不改变网络超时或缓冲策略。
    limited.probesize = 16 * 1024 * 1024
    limited.maxAnalyzeDuration = 10 * 1_000_000
    do {
      let result = try await load(limited)
      try Task.checkCancellation()
      if complete(result, audioIndex: audioIndex, sourceRate: sourceRate()) { return }
    } catch {
      try Task.checkCancellation()
      guard !(error is CancellationError), incompleteOpen(error, info: failure()) else { throw error }
    }
    log(.info, "[Playback] 快速探测未确认完整音视频和字幕轨，恢复默认探测范围")
    var full = options
    beforeReopen(&full)
    _ = try await load(full)
  }
}
