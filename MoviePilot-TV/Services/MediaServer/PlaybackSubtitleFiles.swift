import AetherLibavcodec
import Foundation

/// 每次实际播放文件独占目录。一次只准备当前选择的轨道，改选时由播放器取消旧下载。
@MainActor
final class PlaybackSubtitleFiles {
  nonisolated deinit { try? FileManager.default.removeItem(at: directory) }
  private let connection: any MediaServerConnection
  private let tracks: [ExternalSubtitle]
  private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  private var files: [String: URL] = [:]
  private var closed = false

  init(connection: any MediaServerConnection, tracks: [ExternalSubtitle]) {
    self.connection = connection
    self.tracks = tracks
  }

  private func check() throws {
    try Task.checkCancellation()
    guard !closed else { throw CancellationError() }
    try connection.validateForReading()
  }

  func localFile(for track: ExternalSubtitle) async throws -> URL {
    try check()
    guard case .download(let id) = track.delivery, tracks.contains(track) else { throw PlaybackError.notFound }
    if let cached = files[id] { return cached }
    // 文本轨也可能包含内嵌字体，实际内容不一定是服务器标出的 SRT。
    let data = try await connection.downloadSubtitle(track, limit: 64 * 1024 * 1024)
    try check()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let local = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(track.formatHint ?? "txt")
    do {
      try await Self.save(data, to: local)
      try check()
    } catch {
      try? FileManager.default.removeItem(at: local)
      throw error
    }
    files[id] = local
    return local
  }

  /// 非空的文字字幕要等引擎解码才知道是否可用。撤销注册后只丢弃这一轨的文件。
  func discard(_ track: ExternalSubtitle) {
    guard let id = track.downloadID, let file = files.removeValue(forKey: id) else { return }
    try? FileManager.default.removeItem(at: file)
  }

  @concurrent private nonisolated static func save(_ data: Data, to url: URL) async throws {
    try Task.checkCancellation()
    if url.pathExtension == "sup" { try validatePGS(data) }
    try Task.checkCancellation()
    try data.write(to: url, options: .atomic)
  }

  /// 引擎在异步解码前就激活图片轨，失败时没有回调。交付前先用同一解码器确认至少一幅图，
  /// 不依赖当前时刻有字幕。之后只检查 SUP 分段完整性，不解码整部电影的位图。
  private nonisolated static func validatePGS(_ data: Data) throws {
    let invalid = URLError(.cannotDecodeContentData)
    guard let codec = avcodec_find_decoder(AV_CODEC_ID_HDMV_PGS_SUBTITLE),
      let context = avcodec_alloc_context3(codec) else { throw invalid }
    defer {
      var pointer: UnsafeMutablePointer<AVCodecContext>? = context
      avcodec_free_context(&pointer)
    }
    guard avcodec_open2(context, codec, nil) >= 0, let packet = av_packet_alloc() else { throw invalid }
    defer {
      var pointer: UnsafeMutablePointer<AVPacket>? = packet
      av_packet_free(&pointer)
    }
    var decoded = false
    var ended = false
    var offset = data.startIndex
    while offset < data.endIndex {
      try Task.checkCancellation()
      // PG、PTS、DTS 共 10 字节。解码器从段类型和两字节大端长度开始读取。
      guard data.endIndex - offset >= 13, data[offset] == 0x50, data[offset + 1] == 0x47 else { throw invalid }
      offset += 10
      let size = 3 + Int(data[offset + 1]) * 256 + Int(data[offset + 2])
      guard size <= data.endIndex - offset else { throw invalid }
      ended = data[offset] == 0x80
      if !decoded {
        guard av_new_packet(packet, Int32(size)) >= 0, let bytes = packet.pointee.data else { throw invalid }
        defer { av_packet_unref(packet) }
        data.copyBytes(to: bytes, from: offset..<(offset + size))
        var subtitle = AVSubtitle()
        defer { avsubtitle_free(&subtitle) }
        var gotSubtitle: Int32 = 0
        guard avcodec_decode_subtitle2(context, &subtitle, &gotSubtitle, packet) >= 0 else { throw invalid }
        decoded = gotSubtitle != 0 && subtitle.num_rects > 0
      }
      offset += size
    }
    guard decoded && ended else { throw invalid }
  }

  func retire() {
    closed = true
    files.removeAll()
  }

  func close() {
    retire()
    try? FileManager.default.removeItem(at: directory)
  }
}

extension ExternalSubtitle {
  /// 尚未下载的字幕只有菜单编号。与引擎登记的实际轨号之间的映射只在当前载入内有效。
  @MainActor func menuID(at offset: Int) -> Int {
    switch delivery {
    case .engine: PlayerTrack.externalSubtitleID(at: offset)
    case .download: Int(Int32.max) - offset
    }
  }

  @MainActor func menuTrack(at offset: Int) -> PlayerTrack {
    let codec: String = switch formatHint {
    case "sup": "pgssub"
    case "srt": "subrip"
    case "ssa": "ass"
    case "vtt": "webvtt"
    default: formatHint ?? ""
    }
    return PlayerTrack(
      id: menuID(at: offset), title: title, language: language, codec: codec,
      isDefault: isDefault, isForced: isForced, isExternal: true, isHearingImpaired: isHearingImpaired)
  }
}
