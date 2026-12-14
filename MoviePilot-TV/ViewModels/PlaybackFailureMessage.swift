import AetherEngine
import Foundation

/// 播放失败时给用户看的提示，按引擎的失败类别（`PlaybackErrorKind`）和底层错误区分。
/// 完整错误照旧写日志；这里只给出用户能理解、和真实原因一致的一句话。不按引擎的错误原文分类：
/// 原生路径上那段文字是系统按设备语言翻译过的。
/// 提示经全局通知胶囊单行显示，保持简短，不要写成多行长句。
nonisolated enum PlaybackFailureMessage {
  /// 播放器没能创建时用的类别（不是引擎的类别）。
  static let initializationKind = "playerInitializationFailed"

  /// 引擎的每个已知类别都对应一句话；`default` 只接引擎下一个版本新加的类别。
  static func message(
    for failure: PlaybackFailure, source: ServerMediaSource? = nil, beforeFirstFrame: Bool = true
  ) -> String {
    if failure.kind == initializationKind { return playerInitializationFailed }
    let kind = failure.kind.map(PlaybackErrorKind.init(rawValue:))
    if beforeFirstFrame, source?.container?.lowercased() == "bluray",
      kind == .sourceRefused || kind == .sourceOpenFailed || kind == .noPlayableTrackWithinBudget,
      !isNetworkFailure(failure), failure.underlyingCode != 401, failure.underlyingCode != 403
    {
      return "暂不支持这种蓝光文件夹，请转成 ISO"
    }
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
          ? "Emby 读不到这个 STRM 指向的地址，请检查链接是否有效"
          : "Emby 暂时读不到这个 STRM 指向的地址，请稍后再试"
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
      // 只出现在宿主自建 `IOReader` 的片源；本应用只用 URL 片源，列出来免得落到通用提示。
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

  /// 已记住的手动版本在首帧前失败时怎么处理这份记忆。
  enum RememberedVersionAction: Equatable {
    /// 能确定片源本身永久不可播：遗忘，下次恢复自动选版。
    case forget
    /// 这次读不到片源（网络波动、鉴权、限流、证书、反向代理或 Emby 代转的 5xx、没有状态码）：
    /// 保留用户的选择，提示里补一句换版出口，免得一直读不到的版本卡住这个条目。
    case keepOfferingSwitch
    /// 设备环境的问题（播放器没建好、音频会话、存储空间等）：保留选择，换版本也没用，不补提示。
    case keep
  }

  /// 只看失败本身：片源是本地还是远程、什么容器都不影响判定。引擎下一个版本新加的类别先按 `keep` 处理。
  static func rememberedVersionAction(for failure: PlaybackFailure) -> RememberedVersionAction {
    if failure.kind == initializationKind { return .keep }
    guard let raw = failure.kind else { return .keep }
    switch PlaybackErrorKind(rawValue: raw) {
    case .sourceOpenFailed, .nativeItemFailed:
      return isNetworkFailure(failure) ? .keepOfferingSwitch : .forget
    case .sourceRefused:
      // 404 / 410 明确表示片源不在了。其余状态码都可能只是一次临时故障。
      let code = failure.underlyingCode
      return code == 404 || code == 410 ? .forget : .keepOfferingSwitch
    case .sourceFabricatesRanges, .customSourceProbeFailed, .encryptedWithoutKey, .decryptionFailed,
      .dolbyVisionRequiresHardware, .hlsFormatUnsupported, .hlsPlaylistOnRawLivePath,
      .demuxedAudioLiveUnsupported, .noPlayableTrackWithinBudget, .masterPlaylistRejected,
      .softwarePipelineFailed, .audioBridgeProducedNoOutput:
      return .forget
    case .sourceRateLimited, .sourceCertificateRejected, .hlsIngestFailed, .liveSourceUnavailable,
      .liveReloadNeverReady, .vodSourceFailed:
      return .keepOfferingSwitch
    case .audioSessionFailed, .audioTrackSwitchFailed, .reloadFailed, .storageExhausted:
      return .keep
    default:
      return .keep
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
  static let playerInitializationFailed = "播放器初始化失败，请稍后重试"
  static let playbackFailedGeneric = "播放器出错，无法播放该影片"

  /// 记住的版本首帧前读不到片源（`RememberedVersionAction.keepOfferingSwitch`）时补一句换版出口：
  /// 播放器没打开，版本菜单也就用不了。
  /// 只写去哪里操作，接在失败原因后面保持一行；清除范围和后果由设置页的确认框说明。
  static let rememberedVersionHint = "可在「设置 → 播放设置」清除选版记忆"

  static func withRememberedVersionHint(_ message: String) -> String {
    "\(message)；\(rememberedVersionHint)"
  }

  /// FFmpeg 的 `AVERROR_INVALIDDATA`（`FFERRTAG('I','N','D','A')`）：数据不是认得的格式。
  static let invalidDataCode = -1_094_995_529

  private static func isNetworkFailure(_ failure: PlaybackFailure) -> Bool {
    failure.underlyingDomain == NSURLErrorDomain
  }
}
