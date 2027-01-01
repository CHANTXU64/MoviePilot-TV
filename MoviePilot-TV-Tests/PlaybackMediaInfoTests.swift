import AetherEngine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 播放界面「媒体信息」面板显示的内容。
@MainActor
final class PlaybackMediaInfoTests: XCTestCase {
  private typealias Info = PlaybackMediaInfo

  private func audio(
    _ codec: String, channels: Int = 8, layout: String? = nil, profile: String? = nil,
    isAtmos: Bool = false, isDTSX: Bool = false
  ) -> TrackInfo {
    TrackInfo(
      id: 1, name: "", codec: codec, language: nil, channels: channels, isDefault: true, isAtmos: isAtmos,
      channelLayout: layout, profile: profile, isDTSX: isDTSX)
  }

  // MARK: 文字

  func testVideoTextNamesResolutionRangeAndCodec() {
    XCTAssertEqual(Info.videoTitle(width: 3840, height: 1600, range: .dolbyVision), "4K 杜比视界")
    XCTAssertEqual(
      Info.videoTitle(width: 3840, height: 2160, range: .dolbyVision, dolbyVisionProfile: 7), "4K 杜比视界 P7")
    XCTAssertEqual(Info.videoTitle(width: 1920, height: 1080, range: .sdr), "1080p SDR")
    XCTAssertEqual(Info.videoTitle(width: 1920, height: 1080, range: .sdr, isInterlaced: true), "1080i SDR")
    XCTAssertEqual(Info.videoTitle(width: 720, height: 576, range: .sdr, isInterlaced: true), "576i SDR")
    XCTAssertEqual(Info.videoTitle(width: 720, height: 576, range: .sdr), "576p SDR", "低于 720p 按实际高度写")
    XCTAssertEqual(Info.videoTitle(width: 1920, height: 800, range: .sdr), "1080p SDR", "上下黑边裁掉后仍是 1080p")
    XCTAssertEqual(
      Info.videoTitle(width: 1440, height: 1080, range: .sdr, isInterlaced: true), "1080i SDR", "电视录制的 1080i 只有 1440 宽")
    XCTAssertEqual(Info.videoTitle(width: 2880, height: 2160, range: .hdr10), "4K HDR10")
    XCTAssertEqual(Info.videoTitle(width: 2560, height: 1440, range: .sdr), "1440p SDR", "不能和下面的尺寸对不上")
    XCTAssertNil(Info.videoTitle(width: 0, height: 0, range: .sdr), "还没读到画面尺寸时不写默认的 SDR")

    XCTAssertEqual(Info.videoCodec("hevc", bitDepth: 10), "HEVC 10 bit")
    XCTAssertEqual(Info.videoCodec("h264", bitDepth: nil), "H.264")
    XCTAssertNil(Info.videoCodec(nil, bitDepth: 10), "只有位深时不单独显示")

    XCTAssertEqual(Info.frameRate(24000.0 / 1001), "23.976 帧/秒")
    XCTAssertEqual(Info.frameRate(25), "25 帧/秒")
    XCTAssertNil(Info.frameRate(0))
    XCTAssertEqual(Info.bitrate(58_240_000), "58.2 Mbps")
    XCTAssertEqual(Info.bitrate(640_000), "640 kbps")
    XCTAssertNil(Info.bitrate(0), "文件没写码率时引擎给 0")
    XCTAssertNil(Info.bitrate(nil))
    for value in [Double(Int64.max), .infinity, .nan] {
      XCTAssertNil(Info.bitrate(value), "片源乱填的码率不能让 App 崩溃")
    }
  }

  func testDecodingFollowsEngineDecoderLabel() {
    XCTAssertEqual(Info.decoding("VideoToolbox HEVC (HW)"), "硬件解码")
    XCTAssertEqual(Info.decoding("dav1d AV1 (SW)"), "软件解码")
    XCTAssertNil(Info.decoding("AVPlayer"), "认不出时不猜")
    XCTAssertNil(Info.decoding(nil))
  }

  func testAudioFormatReadsObjectAudioAndDTSFamily() {
    XCTAssertEqual(Info.audioFormat(audio("truehd", profile: "Dolby TrueHD + Dolby Atmos")), "TrueHD 全景声")
    XCTAssertEqual(Info.audioFormat(audio("truehd")), "TrueHD")
    XCTAssertEqual(Info.audioFormat(audio("eac3", isAtmos: true)), "E-AC-3 全景声")
    XCTAssertEqual(Info.audioFormat(audio("dca", profile: "DTS-HD MA")), "DTS-HD MA")
    XCTAssertEqual(Info.audioFormat(audio("dca", profile: "DTS-HD MA + DTS:X", isDTSX: true)), "DTS:X")
    XCTAssertEqual(Info.audioFormat(audio("dca")), "DTS")
    XCTAssertEqual(Info.audioFormat(audio("pcm_s24le")), "PCM")
    XCTAssertEqual(Info.audioFormat(audio("aac", profile: "LC")), "AAC")
    XCTAssertEqual(Info.audioFormat(audio("mp3float")), "MP3", "引擎给的是解码器名")
    XCTAssertEqual(Info.audioFormat(audio("aac_latm")), "AAC")
    XCTAssertNil(Info.audioFormat(audio("unknown")))
  }

  func testAudioNameKeepsTitleSoSameLanguageTracksDiffer() {
    XCTAssertEqual(Info.audioName(PlayerTrack(id: 1, title: "粤语", language: "chi", codec: "ac3")), "粤语")
    XCTAssertEqual(
      Info.audioName(PlayerTrack(id: 1, language: "eng", codec: "ac3")), PlayerTrackLabel.languageName("eng"))
    XCTAssertNil(Info.audioName(PlayerTrack(id: 1, language: "und", codec: "ac3")), "不写「未知语言」")
    XCTAssertNil(Info.audioName(PlayerTrack(id: 1, codec: "ac3")))
  }

  func testChannelsPreferDeclaredLayout() {
    XCTAssertEqual(Info.channels(audio("aac", channels: 1)), "单声道")
    XCTAssertEqual(Info.channels(audio("aac", channels: 2, layout: "stereo")), "立体声")
    XCTAssertEqual(Info.channels(audio("ac3", channels: 6, layout: "5.1(side)")), "5.1 声道")
    XCTAssertEqual(Info.channels(audio("ac3", channels: 5, layout: "5.0")), "5.0 声道")
    XCTAssertEqual(Info.channels(audio("dca", channels: 8)), "7.1 声道")
    XCTAssertEqual(Info.channels(audio("flac", channels: 4, layout: "quad")), "4 声道")
    XCTAssertNil(Info.channels(audio("aac", channels: 0)))
  }

  func testConvertedObjectAudioSaysItBecomesSurround() {
    let atmos = audio("truehd", profile: "Dolby TrueHD + Dolby Atmos")
    let output = { Info.audioOutput($0, track: $1, pipeline: $2) }
    XCTAssertEqual(output(.bridged, atmos, "TrueHD Atmos → EAC3 bridge"), "转为 E-AC-3 普通环绕声")
    XCTAssertEqual(output(.bridged, atmos, "TrueHD Atmos → FLAC bridge"), "转为 FLAC 普通环绕声")
    XCTAssertEqual(output(.bridged, atmos, nil), "转为普通环绕声", "认不出格式时不猜")
    XCTAssertEqual(output(.decoded, audio("dca", isDTSX: true), nil), "转为 PCM 普通环绕声")
    XCTAssertEqual(output(.bridged, audio("dca", profile: "DTS-HD MA"), "DTS-HD MA → PCM bridge"), "转为 PCM")
    XCTAssertEqual(output(.bridged, audio("eac3"), "EAC3 → FLAC bridge"), "转为 FLAC", "片源的编码不当成输出格式")
    XCTAssertEqual(output(.bridged, audio("dca"), nil), "转换后输出")
    XCTAssertEqual(output(.streamCopy, audio("eac3", isAtmos: true), "Stream-copy (EAC3+JOC Atmos)"), "原样输出")
    XCTAssertEqual(
      output(.streamCopy, audio("eac3", isAtmos: true), "Stream-copy (EAC3 5.1 core; Atmos objects decode silent)"),
      "只输出 5.1 声道，没有全景声")
    XCTAssertEqual(output(.droppedNoPipeline, atmos, nil), "无法播放")
    XCTAssertNil(output(.playerManaged, atmos, "AVPlayer"), "系统自己选轨时不猜输出方式")
  }

  func testUpscaleAndInterlacedTextOnlyAppearWhenTheyApply() {
    XCTAssertEqual(Info.upscale(to: CGSize(width: 3840, height: 1600), wasDisabled: false), "超分到 3840 × 1600")
    XCTAssertEqual(Info.upscale(to: nil, wasDisabled: true), "超分已自动关闭")
    XCTAssertNil(Info.upscale(to: nil, wasDisabled: false))

    var info = Info()
    info.video.size = "1920 × 1080"
    info.video.scan = "隔行扫描"
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), ["尺寸 1920 × 1080 · 隔行扫描"])
    info.video.size = nil
    info.video.scan = nil
    info.video.output = "SDR"
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), ["画面输出 SDR"], "没有放大时不提超分")
    info.video.upscale = "超分到 3840 × 2160"
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), ["画面输出 SDR · 超分到 3840 × 2160"])
  }

  func testSubtitleAndContainerText() {
    XCTAssertEqual(Info.subtitleFormat(PlayerTrack(id: 1, codec: "pgssub", isForced: true)), "PGS · 强制")
    XCTAssertEqual(Info.subtitleFormat(PlayerTrack(id: 1, codec: "subrip", isExternal: true)), "SRT · 外挂")
    XCTAssertEqual(Info.subtitleFormat(PlayerTrack(id: 1, codec: "ass")), "ASS")
    XCTAssertEqual(Info.subtitleFormat(PlayerTrack(id: 1, codec: "dvbsub")), "DVB 字幕")
    XCTAssertEqual(Info.subtitleFormat(PlayerTrack(id: 1, codec: "libzvbi_teletextdec")), "图文电视字幕")
    XCTAssertNil(Info.subtitleFormat(PlayerTrack(id: 1, codec: "unknown")))

    XCTAssertEqual(Info.container("matroska,webm"), "MKV")
    XCTAssertEqual(Info.container("mov,mp4,m4a,3gp,3g2,mj2"), "MP4")
    XCTAssertEqual(Info.container("iso"), "ISO 原盘")
    XCTAssertEqual(Info.container("bluray"), "蓝光原盘")
    XCTAssertNil(Info.container(" "), "服务器没给格式时不猜成 MKV")
    XCTAssertNil(Info.container(nil))

    XCTAssertEqual(Info.container("strm", opened: "MKV"), "MKV", "STRM 是链接文件，不是视频的格式")
    XCTAssertNil(Info.container("strm", opened: nil))
    XCTAssertEqual(Info.container(nil, opened: Info.container("mpegts")), "TS")
    XCTAssertEqual(Info.container("mov", opened: "MP4"), "MOV", "引擎分不开 MOV 和 MP4")
    XCTAssertEqual(Info.container("iso", opened: "TS"), "ISO 原盘")
  }

  func testLiveReadingsText() {
    XCTAssertEqual(Info.buffered(until: 148.7, from: 100), "48 秒")
    XCTAssertEqual(Info.buffered(until: 238.9, from: 100), "2 分 18 秒")
    XCTAssertEqual(Info.buffered(until: 3850, from: 100), "1 小时 2 分")
    XCTAssertNil(Info.buffered(until: .greatestFiniteMagnitude, from: 0))
    XCTAssertEqual(Info.buffered(until: 90, from: 100), "0 秒", "刚跳转完缓冲终点还没跟上时不出负数")
    XCTAssertNil(Info.buffered(until: .infinity, from: 100))
    XCTAssertEqual(Info.memory(432_013_312), "412 MB")
    XCTAssertGreaterThan(Info.memoryFootprint() ?? 0, 0)
  }

  /// 大小随起播时读到的片源一起给，两种连接都带。
  func testFileSizeComesWithTheSource() throws {
    let emby = try JSONDecoder().decode(
      EmbyMediaSource.self, from: Data(#"{"Id":"a","Container":"mkv","Size":62534725632}"#.utf8))
    XCTAssertEqual(PlaybackMediaSourceInfo(source: emby.serverSource()).fileSize, 62_534_725_632)
    let moviePilot = try JSONDecoder().decode(
      MoviePilotMediaItem.Source.self, from: Data(#"{"id":"a","size":62534725632}"#.utf8))
    XCTAssertEqual(moviePilot.size, 62_534_725_632)

    XCTAssertEqual(Info.fileSize(62_534_725_632), "58.24 GB")
    XCTAssertNil(Info.fileSize(nil))
    XCTAssertNil(Info.fileSize(0))
    XCTAssertNil(Info.fileSize(159), "STRM 链接文件自己的大小不当成视频大小")
  }

  // MARK: 界面

  func testDetailsDistinguishConversionFromConfirmedDisplayAndFEL() {
    var info = Info()
    info.video.setDynamicRange(.unconfirmedSent(.dolbyVision), conversion: .hdr10PlusToProfile81, fold: nil)
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), [
      "格式转换 HDR10+ → 杜比视界 P8.1", "画面输出 杜比视界（待确认）",
    ])
    info.video.setDynamicRange(.confirmed(.sdr), conversion: .hdr10PlusToProfile81, fold: nil)
    XCTAssertEqual(info.video.output, "SDR")
    XCTAssertEqual(info.video.conversion, "HDR10+ → 杜比视界 P8.1")
    let states: [(DolbyVisionFoldState?, String)] = [
      (nil, ""), (.notBuilt, " · FEL 不可用"), (.notApplicable, " · FEL 不适用"),
      (.off(.loadOption), " · FEL 已关闭"), (.off(.separateAudioSource), " · FEL 未启用"),
      (.active, " · FEL 增强中"), (.paused(.displayWithoutDolbyVision), " · FEL 已暂停"),
      (.failed, " · FEL 增强失败"),
    ]
    for (state, suffix) in states {
      info.video.setDynamicRange(.confirmed(.dolbyVision), conversion: .profile7ToProfile81, fold: state)
      XCTAssertEqual(info.video.conversion, "P7 → P8.1" + suffix)
      XCTAssertEqual(info.video.output, "杜比视界")
    }
    info.video.setDynamicRange(.confirmed(.hdr10Plus), conversion: nil, fold: .active)
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), ["画面输出 HDR10+"], "没有转换时不能残留上一条目的增强状态")
  }

  func testTransferRowsDistinguishNetworkAndLocalReadingsByRoute() {
    var info = Info()
    var transfer = Info.Transfer()
    let time = ContinuousClock.now
    transfer.record(route: .loopback, sourceBytes: 62_534_725_632 - 10_000_000, playerBytes: 0,
      at: time.advanced(by: .seconds(-1)))
    transfer.record(route: .loopback, sourceBytes: 62_534_725_632, playerBytes: 7_280_000, at: time)
    info.setTransfer(
      route: .loopback, isNetworkSource: true, transfer: transfer, cachedBytes: 0, hits: nil, misses: nil, at: time)
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)), [
      "下载速度 80 Mbps", "本机传输 58.2 Mbps", "片源读取 58.24 GB",
    ])
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info.waitingForReadings)), [
      "下载速度 —", "本机传输 —", "片源读取 58.24 GB",
    ])
    XCTAssertEqual(rows(MediaDetailsFullContent.audioRows(info)), ["缓存 0 B"])
    transfer.record(route: .software, sourceBytes: 0, playerBytes: 8000, at: time.advanced(by: .seconds(-1)))
    transfer.record(route: .software, sourceBytes: 80_000, playerBytes: 8000, at: time)
    info.setTransfer(
      route: .software, isNetworkSource: true, transfer: transfer, cachedBytes: 512, hits: 2, misses: 1, at: time)
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)).first, "下载速度 640 kbps")
    XCTAssertNil(info.localThroughput)
    XCTAssertEqual(rows(MediaDetailsFullContent.audioRows(info)), ["缓存 512 B · 跳转命中 2/3"])
    transfer.record(route: .software, sourceBytes: -1, playerBytes: nil, at: time)
    info.setTransfer(
      route: .software, isNetworkSource: true, transfer: transfer, cachedBytes: -1, hits: 0, misses: 0, at: time)
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)), ["下载速度 —", "片源读取 —"])
    XCTAssertEqual(rows(MediaDetailsFullContent.audioRows(info)), ["缓存 —"])
    transfer.record(route: .remoteBypass, sourceBytes: 0, playerBytes: 0, at: time.advanced(by: .seconds(-1)))
    transfer.record(route: .remoteBypass, sourceBytes: 0, playerBytes: 7_280_000, at: time)
    info.setTransfer(
      route: .remoteBypass, isNetworkSource: true, transfer: transfer, readerBytes: 42,
      cachedBytes: nil, hits: nil, misses: nil, at: time)
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)), ["下载速度 58.2 Mbps", "片源读取 " + Int64(7_280_000).formattedBytes()])
    XCTAssertTrue(MediaDetailsFullContent.audioRows(info).isEmpty)
    transfer.record(route: .loopback, sourceBytes: 400, playerBytes: 1000, at: time)
    info.setTransfer(
      route: .loopback, isNetworkSource: false, transfer: transfer, cachedBytes: nil, hits: nil, misses: nil, at: time)
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)), ["本机传输 —"], "本地文件不显示网络下载")
    for route: VideoRoute in [.none, .audio] {
      info.setTransfer(
        route: route, isNetworkSource: true, transfer: transfer, readerBytes: 0,
        cachedBytes: nil, hits: nil, misses: nil, at: time)
      XCTAssertTrue(MediaDetailsFullContent.liveRows(info).isEmpty)
      XCTAssertTrue(MediaDetailsFullContent.audioRows(info).isEmpty)
    }
  }

  func testMissingThroughputKeepsTheSameRowsWithoutReusingOldSpeed() {
    var info = Info()
    info.source = "直连 Emby"
    info.bitrate = "—"
    info.buffered = "16 秒"
    info.memory = "520 MB"
    var transfer = Info.Transfer()
    var tick = ContinuousClock.now
    let titles = ["来源", "实时码率", "下载速度", "本机传输", "片源读取", "缓冲", "内存"]
    info.setTransfer(
      route: .loopback, isNetworkSource: true, transfer: transfer, cachedBytes: nil, hits: nil, misses: nil, at: tick)
    XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.title), titles)
    XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.value), ["直连 Emby", "—", "—", "—", "—", "16 秒", "520 MB"])
    info.bitrate = "20 Mbps"
    let totals: [Int64] = [512, 1_500_512, 1_500_512, 2_500_512]
    for (i, total) in totals.enumerated() {
      tick = tick.advanced(by: .seconds(1))
      transfer.record(route: .loopback, sourceBytes: total, playerBytes: Int64(i) * 1_000_000, at: tick)
      let sample = transfer.rates(for: .loopback, at: tick)
      XCTAssertEqual(sample.download, [nil, 12_000_000, nil, 8_000_000][i])
      XCTAssertEqual(sample.local, i > 0 ? 8_000_000 : nil)
      info.setTransfer(
        route: .loopback, isNetworkSource: true, transfer: transfer, cachedBytes: nil, hits: nil, misses: nil, at: tick)
      XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.title), titles)
      XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.value), [
        "直连 Emby", "20 Mbps", ["—", "12 Mbps", "—", "8 Mbps"][i], i > 0 ? "8 Mbps" : "—",
        total.formattedBytes(), "16 秒", "520 MB",
      ])
    }
    XCTAssertEqual(MediaDetailsFullContent.liveRows(info.waitingForReadings).map(\.value), [
      "直连 Emby", "—", "—", "—", totals[3].formattedBytes(), "16 秒", "520 MB",
    ])
    let expired = tick.advanced(by: .seconds(2))
    info.setTransfer(
      route: .loopback, isNetworkSource: true, transfer: transfer, cachedBytes: nil, hits: nil, misses: nil, at: expired)
    XCTAssertEqual(info.downloadSpeed, "—")
    XCTAssertEqual(info.localThroughput, "—")
    XCTAssertEqual(info.sourceBytes, totals[3].formattedBytes())
    XCTAssertNil(transfer.rates(for: .software, at: tick).download)
    tick = tick.advanced(by: .seconds(1))
    transfer.record(route: .loopback, sourceBytes: 1, playerBytes: nil, at: tick)
    XCTAssertNil(transfer.rates(for: .loopback, at: tick).download)
    tick = tick.advanced(by: .seconds(3))
    transfer.record(route: .loopback, sourceBytes: 1000, playerBytes: 1000, at: tick)
    XCTAssertNil(transfer.rates(for: .loopback, at: tick).download)
  }

  func testMissingReadingsDropLinesAndSections() {
    var info = Info()
    XCTAssertTrue(MediaDetailsBriefContent.sections(info).isEmpty)
    XCTAssertTrue(MediaDetailsFullContent.videoRows(info).isEmpty, "什么都没读到时一行不显示，不写「未知」")
    XCTAssertTrue(MediaDetailsFullContent.audioRows(info).isEmpty)
    XCTAssertTrue(MediaDetailsFullContent.liveRows(info).isEmpty)

    info.video.title = "4K HDR10"
    info.video.codec = "HEVC 10 bit"
    info.subtitle = .off
    info.container = "MKV"
    info.audioTrackCount = 2
    info.source = "直连 Emby"
    XCTAssertEqual(
      MediaDetailsBriefContent.sections(info),
      [
        .init("视频", ["4K HDR10", "HEVC 10 bit"]), .init("字幕", ["未开启"]), .init("文件", ["MKV", "2 条音轨"]),
      ].compactMap { $0 })
    XCTAssertEqual(rows(MediaDetailsFullContent.videoRows(info)), ["视频 4K HDR10", "编码 HEVC 10 bit"])
    XCTAssertEqual(rows(MediaDetailsFullContent.audioRows(info)), ["字幕 未开启", "文件 MKV · 2 条音轨"])
    XCTAssertEqual(rows(MediaDetailsFullContent.liveRows(info)), ["来源 直连 Emby"])
  }

  /// 软件解码打不开音轨时引擎仍给出选中的音轨，简要显示也要看得出没有声音。
  func testBriefSaysWhenSelectedTrackCannotPlay() {
    var info = Info()
    info.audio = Info.Audio(format: "TrueHD", channels: "7.1 声道", name: "英语", output: "转为 FLAC")
    XCTAssertEqual(MediaDetailsBriefContent.sections(info).first?.lines, ["TrueHD", "7.1 声道", "英语"])
    info.audio?.output = Info.audioOutput(.droppedNoPipeline, track: audio("truehd"), pipeline: nil)
    XCTAssertEqual(MediaDetailsBriefContent.sections(info).first?.lines, ["TrueHD", "无法播放", "7.1 声道", "英语"])
  }

  /// 详细显示要包含简要显示的每一项，切换后不会少东西。
  func testDetailedContentKeepsEverythingShownInBrief() {
    var info = Info()
    info.video = Info.Video(
      title: "4K 杜比视界", size: "3840 × 1600", codec: "HEVC 10 bit", frameRate: "23.976 帧/秒", bitrate: "58.2 Mbps",
      decoding: "硬件解码", output: "HDR10")
    info.audio = Info.Audio(
      format: "TrueHD 全景声", channels: "7.1 声道", name: "英语", bitrate: "4.1 Mbps", output: "转为 E-AC-3 普通环绕声")
    info.subtitle = Info.Subtitle(name: "简体中文", format: "PGS")
    info.container = "MKV"
    info.fileSize = "58.24 GB"
    info.audioTrackCount = 3
    info.subtitleTrackCount = 5

    let detailed = rows(MediaDetailsFullContent.videoRows(info) + MediaDetailsFullContent.audioRows(info))
      .joined(separator: "\n")
    for line in MediaDetailsBriefContent.sections(info).flatMap(\.lines) {
      XCTAssertTrue(detailed.contains(line), "详细显示里少了「\(line)」")
    }
    XCTAssertTrue(detailed.contains("画面输出 HDR10"))
    XCTAssertTrue(detailed.contains("声音输出 转为 E-AC-3 普通环绕声"))
  }

  private func rows(_ rows: [MediaDetailsFullContent.Row]) -> [String] {
    rows.map { "\($0.title) \($0.value)" }
  }

  func testDetailedReadingsFitInTheFixedPlayerPanel() {
    var info = Info()
    info.video = .init(
      title: "4K HDR10", size: "3840 × 2160", codec: "HEVC 10 bit", frameRate: "23.976 帧/秒",
      bitrate: "58.2 Mbps", decoding: "硬件解码", output: "HDR10")
    info.audio = .init(format: "E-AC-3", channels: "5.1 声道", name: "中文", bitrate: "640 kbps", output: "普通环绕声")
    info.subtitle = .init(name: "简体中文", format: "PGS")
    info.container = "MKV"
    info.source = "经 MoviePilot 中转"
    info.bitrate = "58.2 Mbps"
    info.buffered = "10 秒"
    info.memory = "650 MB"
    info.droppedFrames = "2"
    info.setTransfer(
      route: .software, isNetworkSource: true, transfer: .init(), readerBytes: 62_534_725_632,
      cachedBytes: 128 * 1_048_576, hits: 13, misses: 1)
    func check(_ info: Info) {
      let view = MediaDetailsFullContent(info: info).padding(.vertical, 8).fixedSize(horizontal: false, vertical: true)
      let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1440, height: 1080))
      XCTAssertLessThanOrEqual(size.height, PlayerPanelLayout.infoPosterHeight)
    }
    check(info)
    info.video.title = "4K 杜比视界 P7"
    info.video.setDynamicRange(.unconfirmedSent(.dolbyVision), conversion: .profile7ToProfile81, fold: .failed)
    info.buffered = "2 小时 18 分"
    info.setTransfer(route: .loopback, isNetworkSource: true, transfer: .init(), readerBytes: 62_534_725_632,
      cachedBytes: 1_500_000_000, hits: nil, misses: nil)
    check(info)
  }

  func testDetailsTabComesLastAndStartsBrief() {
    XCTAssertEqual(VideoPlayerDefaults.supplements.last, .mediaDetails)
    XCTAssertFalse(VideoPlayer.ViewState().showsDetailedMediaInfo, "每次打开播放界面都是简要显示")
  }

  // MARK: 播放器读数

  func testDirectHTTPReservesReadingsBeforeFirstSampleAndAfterReload() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals, openStream: signals.openStream)
    defer { player.stop() }
    player.load(.init(media: .url(try XCTUnwrap(URL(string: "https://example.invalid/movie.mkv")))),
      startTime: nil, selection: .init())
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    var info = try XCTUnwrap(player.readMediaInfo())
    let titles = ["实时码率", "下载速度", "本机传输", "片源读取", "缓冲", "内存"]
    XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.title), titles)
    XCTAssertEqual(info.downloadSpeed, "—")
    XCTAssertEqual(info.bitrate, "—")
    XCTAssertEqual(info.localThroughput, "—")
    XCTAssertEqual(info.sourceBytes, "—")
    signals.beginAudioReload()
    XCTAssertNil(player.readMediaInfo())
    signals.finishReopen(chapters: [])
    let reopened = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(MediaDetailsFullContent.liveRows(reopened).map(\.title), titles)
    XCTAssertEqual(reopened.downloadSpeed, "—")
    signals.beginReloadAfterBackgroundTeardown()
    XCTAssertNil(player.readMediaInfo())
    signals.becomeReadyPaused()
    XCTAssertNil(player.readMediaInfo(), "播放路径尚未确定时保留原面板")
    signals.settleRoute(chapters: [], route: .loopback)
    info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.title), titles)
    XCTAssertEqual(info.downloadSpeed, "—")
    for route: VideoRoute in [.software, .remoteBypass] {
      signals.settleRoute(chapters: [], route: route)
      info = try XCTUnwrap(player.readMediaInfo())
      XCTAssertEqual(MediaDetailsFullContent.liveRows(info).map(\.title), titles.filter { $0 != "本机传输" })
      XCTAssertEqual(info.downloadSpeed, "—")
    }
  }

  func testOpenedFormatIsReadFromEngine() async throws {
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let player = AetherPlayer()
    defer { player.stop() }
    player.load(PlaybackPayload(media: .url(video)), startTime: nil, selection: TrackSelectionPolicy())
    for _ in 0..<500 where !player.isPlaybackReady || !player.hasTelemetryForTesting {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(player.hasTelemetryForTesting)
    let info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(info.container, "MKV")
    XCTAssertNil(info.downloadSpeed)
    XCTAssertNil(info.sourceBytes)
    XCTAssertNil(player.sampledSourceBytesForTesting)
  }

  /// 引擎还停在上一条目时读到的属于上一条目，新条目就绪前不能显示。
  func testReadingsWaitForCurrentItemAndFollowSubtitleSelection() async throws {
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    defer { player.stop() }
    XCTAssertNil(player.readMediaInfo(), "没有载入时没有读数")

    player.load(
      PlaybackPayload(media: .url(try XCTUnwrap(URL(string: "http://127.0.0.1:1/a.mkv")))), startTime: nil,
      selection: TrackSelectionPolicy())
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertNil(player.readMediaInfo(), "读文件期间没有读数")

    engine.subtitleTracks = [
      TrackInfo(id: 3, name: "简英特效", codec: "ass", language: "zh-Hans", isDefault: false),
      TrackInfo(id: 4, name: "CHI (pgssub)", codec: "pgssub", language: "chi", isDefault: false),
    ]
    engine.finishReading(chapters: [])
    var info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(info.subtitleTrackCount, 2)
    XCTAssertEqual(info.subtitle, .off, "有字幕但没开")
    XCTAssertNil(info.video.title)
    XCTAssertNotNil(info.memory)

    engine.activeSubtitleTrackIndex = 3
    info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(info.subtitle, Info.Subtitle(name: "简英特效", format: "ASS"))
    XCTAssertNil(info.audio, "还没有音轨时不写")

    player.audioDeliveryDidChange(.droppedNoPipeline)
    info = try XCTUnwrap(player.readMediaInfo())
    XCTAssertEqual(MediaDetailsBriefContent.sections(info).first { $0.title == "音频" }?.lines, ["无法播放"])
    XCTAssertEqual(rows(MediaDetailsFullContent.audioRows(info)).first, "声音输出 无法播放")

    player.load(
      PlaybackPayload(media: .url(try XCTUnwrap(URL(string: "http://127.0.0.1:1/b.mkv")))), startTime: nil,
      selection: TrackSelectionPolicy())
    XCTAssertNil(player.readMediaInfo(), "换条目后不再给上一条目的读数")
  }
}
