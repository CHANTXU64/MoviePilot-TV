import AetherEngine
import Foundation

/// 播放失败时给用户看的提示，按引擎的失败类别（`PlaybackErrorKind`）和底层错误区分。
/// 完整错误照旧写日志；这里只给出用户能理解、和真实原因一致的一句话。不按引擎的错误原文分类：
/// 原生路径上那段文字是系统按设备语言翻译过的。
nonisolated enum PlaybackFailureMessage {
  /// 应用在等待起播时检测到的失败。
  static let missingVideoKind = "playerMissingVideo"
  static let firstFrameTimeoutKind = "playerFirstFrameTimeout"
  static let playbackStartTimeoutKind = "playerPlaybackStartTimeout"
  static let versionMismatchKind = "proxyVersionMismatch"

  /// 只在没法通过 MoviePilot 读盘时用。读过盘的失败要写读盘的原因。
  static let unsupportedDiscFolder = "暂不支持这种蓝光文件夹，请转成 ISO"

  /// 引擎的每个已知类别都对应一句话；`default` 只接引擎下一个版本新加的类别。
  static func message(
    for failure: PlaybackFailure, source: ServerMediaSource? = nil, beforeFirstFrame: Bool = true
  ) -> String {
    if failure.kind == missingVideoKind { return "片源只有音频，没有视频轨道" }
    if failure.kind == firstFrameTimeoutKind { return "等待视频首帧超时" }
    if failure.kind == playbackStartTimeoutKind { return "视频未能及时开始播放" }
    if failure.kind == versionMismatchKind { return "中转返回的文件与所选版本不符，请重新选择版本" }
    let kind = failure.kind.map(PlaybackErrorKind.init(rawValue:))
    if beforeFirstFrame, source?.container?.lowercased() == "bluray",
      kind == .sourceRefused || kind == .sourceOpenFailed || kind == .noPlayableTrackWithinBudget,
      !isNetworkFailure(failure), failure.underlyingCode != 401, failure.underlyingCode != 403
    {
      return unsupportedDiscFolder
    }
    if kind == .sourceRefused && failure.underlyingCode == 501 { return "本次媒体流不可用" }
    switch kind {
    // MARK: 打不开片源

    case .sourceOpenFailed?:
      // 只有底层是网络错误时才提网络；FFmpeg 认不出数据是格式问题。
      if isNetworkFailure(failure) { return sourceUnreachable }
      if beforeFirstFrame, source?.supportsDirectPlay == false { return directPlayUnavailable }
      if failure.ffmpegErrorCode == invalidDataCode { return unknownFormat }
      return loadFailedGeneric
    case .sourceRefused?:
      if let source, source.isRemote, let code = failure.underlyingCode, (500...599).contains(code) {
        return source.container?.lowercased() == "strm"
          ? "媒体服务器读不到这个 STRM 指向的地址，请检查链接是否有效"
          : "媒体服务器暂时读不到这个 STRM 指向的地址，请稍后再试"
      }
      if beforeFirstFrame, source?.supportsDirectPlay == false,
        failure.underlyingCode != 401, failure.underlyingCode != 403
      {
        return directPlayUnavailable
      }
      return sourceRefused
    case .sourceRateLimited?:
      return sourceRateLimited
    case .sourceCertificateRejected?:
      return certificateRejected
    case .sourceFabricatesRanges?:
      // 源把不位于请求偏移的字节当成该偏移返回（IPTV 时移常见），本应用不按地址重读，播不下去。
      return sourceRangesUnreliable
    case .customSourceProbeFailed?:
      return loadFailedGeneric
    case .encryptedWithoutKey?:
      return encryptedSource
    case .decryptionFailed?:
      return decryptionFailed
    case .dolbyVisionRequiresHardware?:
      return dolbyVisionUnavailable

    // MARK: 直播

    case .hlsFormatUnsupported?, .hlsPlaylistOnRawLivePath?:
      return liveFormatUnsupported
    case .hlsIngestFailed?:
      return liveStreamFailed
    case .liveSourceUnavailable?:
      return liveSourceUnavailable
    case .liveReloadNeverReady?:
      return liveReconnectFailed
    case .demuxedAudioLiveUnsupported?:
      return liveAudioUnsupported

    // MARK: 播放中

    case .nativeItemFailed?:
      // 系统播放器失败：底层是网络错误才提网络，否则是格式问题（错误原文按设备语言翻译过，不拿来分类）。
      return isNetworkFailure(failure) ? sourceInterrupted : formatUnsupported
    case .airPlayReceiverRefused?:
      return airPlayReceiverRefused
    case .vodSourceFailed?:
      return isNetworkFailure(failure) ? sourceInterrupted : playbackInterrupted
    case .noPlayableTrackWithinBudget?, .masterPlaylistRejected?:
      return formatUnsupported
    case .softwarePipelineFailed?:
      return decodeFailed
    case .audioSessionFailed?:
      return audioPlaybackFailed
    case .audioTrackSwitchFailed?:
      return audioSwitchFailed
    case .audioBridgeProducedNoOutput?:
      return audioUndecodable
    case .reloadFailed?:
      return playbackInterrupted
    case .storageExhausted?:
      return storageExhausted

    default:
      return playbackFailedGeneric
    }
  }

  /// 电视直播的失败原因。地址来自用户填的直播源，和媒体服务器无关。
  static func liveMessage(for failure: PlaybackFailure) -> String {
    let kind = failure.kind.map(PlaybackErrorKind.init(rawValue:))
    switch kind {
    case .sourceRefused?:
      return failure.underlyingCode == 404 || failure.underlyingCode == 410
        ? "这个频道的播放地址已失效" : "直播源拒绝播放这个频道"
    case .sourceRateLimited?:
      return "直播源限制访问，请稍后重试"
    case .sourceCertificateRejected?:
      return "直播源的证书不受信任，无法播放"
    case .sourceOpenFailed? where failure.ffmpegErrorCode == invalidDataCode, .noPlayableTrackWithinBudget?,
      .masterPlaylistRejected?:
      return liveFormatUnsupported
    case .sourceOpenFailed?, .customSourceProbeFailed?:
      return liveSourceUnavailable
    case .nativeItemFailed?:
      return isNetworkFailure(failure) ? liveStreamFailed : liveFormatUnsupported
    case .encryptedWithoutKey?, .decryptionFailed?:
      return "这个频道受加密保护，无法播放"
    case .dolbyVisionRequiresHardware?, .softwarePipelineFailed?, .audioBridgeProducedNoOutput?:
      return "这台设备无法播放这个频道的格式"
    case .hlsFormatUnsupported?, .hlsPlaylistOnRawLivePath?, .liveSourceUnavailable?, .liveReloadNeverReady?,
      .demuxedAudioLiveUnsupported?, .audioSessionFailed?, .storageExhausted?:
      return message(for: failure)
    default:
      return failure.kind == initializationKind ? playerInitializationFailed : liveStreamFailed
    }
  }

  /// 已记住的手动版本在首帧前失败时怎么处理这份记忆。
  enum RememberedVersionAction: Equatable {
    /// 能确定片源本身永久不可播：遗忘，下次恢复自动选版。
    case forget
    /// 这次不一定读不到片源，或换版本也解决不了：保留用户的选择，下次仍先试它。
    case keep
  }

  /// 只有片源确定不在了（`sourceRefused` 404 / 410），或 FFmpeg 认不出数据时才遗忘；
  /// 其余失败（网络、鉴权、限流、证书、5xx、没有状态码和设备类）都保留。引擎下一个版本新加的类别按 `keep` 处理。
  static func rememberedVersionAction(for failure: PlaybackFailure) -> RememberedVersionAction {
    guard let raw = failure.kind else { return .keep }
    let kind = PlaybackErrorKind(rawValue: raw)
    if failure.ffmpegErrorCode == invalidDataCode { return .forget }
    if kind == .sourceRefused, (failure.underlyingCode == 404 || failure.underlyingCode == 410) {
      return .forget
    }
    return .keep
  }

  /// 失败接下来怎么做。只有片源/格式问题才换版本；音频桥没有输出先换音轨；
  /// 网络、鉴权、限流、证书、设备类和播放中换轨失败照旧退出。
  enum FirstFrameRecovery: Equatable {
    case switchVersion
    case retryAudio
    case fail
  }

  /// 切换线路时只说明上一条线路发生了什么。目标可能是第三方，错误原文也可能含签名地址。
  static func routeFailureReason(_ failure: PlaybackFailure) -> String {
    let reason: String
    switch failure.kind.map(PlaybackErrorKind.init(rawValue:)) {
    case .sourceRefused?:
      if let code = failure.underlyingCode, (300...599).contains(code) { return "HTTP \(code)" }
      reason = "请求被拒绝"
    case .sourceRateLimited?: reason = "请求受限"
    case .sourceCertificateRejected?: reason = "证书不受信任"
    case .sourceOpenFailed?: reason = isNetworkFailure(failure) ? "网络连接失败" : "无法打开片源"
    default: reason = message(for: failure)
    }
    return reason + (failure.underlyingCode.map { "（\($0)）" } ?? "")
  }

  /// 电视直连源站失败时，媒体服务器可能仍有独立的访问权限、网络和证书信任配置。
  static func canTryNextRoute(_ failure: PlaybackFailure, fromDirectSTRM: Bool = false) -> Bool {
    guard let raw = failure.kind else { return false }
    if !fromDirectSTRM, [401, 403, 429].contains(failure.underlyingCode ?? 0) { return false }
    if raw == firstFrameTimeoutKind { return true }
    switch PlaybackErrorKind(rawValue: raw) {
    case .sourceRateLimited, .sourceCertificateRejected:
      return fromDirectSTRM
    case .sourceRefused, .sourceOpenFailed, .sourceFabricatesRanges, .vodSourceFailed, .nativeItemFailed,
      .customSourceProbeFailed, .hlsIngestFailed, .noPlayableTrackWithinBudget:
      return true
    default: return false
    }
  }

  static func firstFrameRecovery(for failure: PlaybackFailure) -> FirstFrameRecovery {
    if failure.kind == missingVideoKind || failure.kind == firstFrameTimeoutKind { return .switchVersion }
    guard let raw = failure.kind else { return .fail }
    let kind = PlaybackErrorKind(rawValue: raw)
    if kind == .audioBridgeProducedNoOutput { return .retryAudio }
    // 401 / 403 和 429 是鉴权与限流问题，换版本不会变好。
    if failure.underlyingCode.map({ [401, 403, 429].contains($0) }) == true { return .fail }
    if isNetworkFailure(failure) { return .fail }
    // HLS 与直播路径的失败都按片源问题处理：换一个版本可能就好了。它们是类别前缀，
    // 引擎以后在这两条路径上新加的类别同样归这里，不用逐个登记。
    if raw.hasPrefix("hls") || raw.hasPrefix("live") { return .switchVersion }
    switch kind {
    case .sourceRefused, .sourceOpenFailed, .nativeItemFailed, .sourceFabricatesRanges,
      .customSourceProbeFailed, .hlsFormatUnsupported, .hlsPlaylistOnRawLivePath,
      .demuxedAudioLiveUnsupported, .dolbyVisionRequiresHardware, .encryptedWithoutKey,
      .decryptionFailed, .noPlayableTrackWithinBudget, .masterPlaylistRejected,
      .softwarePipelineFailed, .vodSourceFailed:
      return .switchVersion
    default:
      return .fail
    }
  }

  // MARK: 文案

  static let dolbyVisionUnavailable = "该片源为杜比视界格式，这台设备无法硬件解码"
  static let sourceUnreachable = "无法从媒体服务器读取片源，请检查网络和服务器状态"
  static let sourceInterrupted = "读取片源中断，请检查网络和服务器状态"
  static let directPlayUnavailable = "Emby 不提供这个文件的直接播放"
  static let sourceRefused = "媒体服务器拒绝提供片源，请检查服务器状态"
  static let sourceRateLimited = "媒体服务器暂时限制访问，请稍后重试"
  static let certificateRejected = "媒体服务器的证书不受信任，无法读取片源"
  static let sourceRangesUnreliable = "片源读取位置异常，无法播放"
  static let encryptedSource = "该片源受加密保护，无法播放"
  static let decryptionFailed = "片源解密失败，无法播放"
  static let unknownFormat = "无法识别该片源的格式，文件可能已损坏"
  static let formatUnsupported = "这台设备无法播放该片源的格式"
  static let liveFormatUnsupported = "该直播源的格式不受支持"
  static let liveStreamFailed = "直播流读取失败，无法继续播放"
  static let liveSourceUnavailable = "直播源连接失败，请检查网络或源状态"
  static let liveReconnectFailed = "直播重新连接后未能起播"
  static let liveAudioUnsupported = "该直播源的音轨格式不受支持"
  static let decodeFailed = "解码失败，无法播放该片源"
  static let audioPlaybackFailed = "音频播放失败，无法继续播放"
  static let audioUndecodable = "该片源的音轨无法解码，无法播放"
  static let audioSwitchFailed = "切换音轨失败，无法继续播放"
  static let storageExhausted = "设备存储空间不足，无法播放"
  static let loadFailedGeneric = "读取片源失败，无法播放该影片"
  static let playbackInterrupted = "播放意外中断，无法继续播放该影片"
  static let airPlayReceiverRefused = "隔空播放设备无法播放此视频，请换用其他设备"
  static let playbackFailedGeneric = "播放器出错，无法播放该影片"
  static let preparationFailedGeneric = "播放失败"

  /// 首帧前改播了另一个版本。
  static func versionSwitched(to name: String?) -> String {
    let display = name?.nilIfBlank
    return display.map { "该版本无法播放，已改播「\($0)」" }
      ?? "该版本无法播放，已改播其他版本"
  }

  static func versionFailed(_ name: String?, reason: String? = nil) -> String {
    let display = name?.nilIfBlank ?? "所选版本"
    let title = "「\(display)」无法播放"
    guard let reason = reason?.nilIfBlank,
      reason != preparationFailedGeneric, reason != playbackFailedGeneric, reason != playbackInterrupted
    else { return title }
    // 片源错误单独显示时带有结论，接在版本名称后只需保留原因。
    let suffix = ["，无法播放", "，无法播放该片源", "，无法播放该影片"].first { reason.hasSuffix($0) }
    return "\(title)：\(reason.dropLast(suffix?.count ?? 0))"
  }

  /// 播放中手动换版的新版本首帧前失败，切回了刚才在播的版本。
  static func versionSwitchedBack(from failed: String?, to origin: String?) -> String {
    let originName = origin?.nilIfBlank ?? "原版本"
    return "\(versionFailed(failed))，已切回「\(originName)」"
  }

  /// 单个版本直接提示失败原因，多个版本只报总数，各自的失败原因写日志。
  static func versionFailureMessage(reason: String, attemptedCount: Int) -> String {
    attemptedCount > 1 ? "已尝试全部 \(attemptedCount) 个版本，都无法播放" : reason
  }

  /// FFmpeg 的 `AVERROR_INVALIDDATA`（`FFERRTAG('I','N','D','A')`）：数据不是认得的格式。
  static let invalidDataCode = -1_094_995_529

  private static func isNetworkFailure(_ failure: PlaybackFailure) -> Bool {
    failure.underlyingDomain == NSURLErrorDomain
  }
}
