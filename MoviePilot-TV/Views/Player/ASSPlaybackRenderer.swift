import CoreGraphics
import CryptoKit
import Foundation
import SwiftLibass
import UIKit

/// 引擎交出的一条 ASS 事件（`preserveASSMarkup` 的原始行），时间是片源时间轴上的秒。
nonisolated struct ASSSubtitleEvent: Equatable, Sendable {
  let text: String
  let start: Double
  let end: Double
}

/// Matroska 里给 ASS 字幕用的内嵌字体。名称只是给 libass 看的附件名。
nonisolated struct ASSSubtitleFont: Equatable, Sendable {
  let name: String
  let data: Data
}

/// 一块已经排版好的字幕画布。`image` 是一整帧（所有特效层合成在一起），`frame` 是它在画面
/// 像素坐标里的位置；调用方按屏幕缩放换算成点。
nonisolated struct ASSRenderedFrame {
  let image: CGImage
  let frame: CGRect
}

/// 用 libass 绘制字幕自带样式。一个播放会话一个实例，换轨只重建 track，不重建库和字体。
///
/// 事件按 libass 的增量接口喂：`ass_process_codec_private` 载入样式头，新事件用
/// `ass_process_chunk` 追加，不再拼整份脚本反复解析。这样暂停或跳转后到达的事件也会立刻生效。
final class ASSPlaybackRenderer {
  enum FrameUpdate {
    /// 与上一帧相同，调用方保留现有画面。
    case unchanged
    /// 当前没有字幕，调用方清掉画面。
    case cleared
    case image(ASSRenderedFrame)
  }

  // 析构在 MainActor 之外执行，句柄在此时已没有其他引用，允许非隔离读取。
  nonisolated(unsafe) private let library: OpaquePointer
  nonisolated(unsafe) private let renderer: OpaquePointer
  nonisolated(unsafe) private var track: UnsafeMutablePointer<ASS_Track>?
  /// 当前轨只保留一份可直接交给 libass 的脚本头。修正事件时复用字节和摘要。
  private var header: (bytes: ContiguousArray<CChar>, digest: SHA256.Digest)?
  /// 已经喂给 libass 的事件行，字体换掉后要按新字体重排，换轨时清空。
  /// 引擎淘汰的历史事件仍留在这里：它们都在播放头之后，清掉只会换来整轨重建。
  private var chunks: [(timecode: Int64, duration: Int64, text: String)] = []
  /// 一条事件行的身份：起点（毫秒）加文本。引擎重发同一行、只改结束时间时身份不变。
  private struct CueIdentity: Hashable {
    let timecode: Int64
    let text: String
  }
  /// libass 里实际保留的事件行 → 时长（毫秒）。真实文件的 ReadOrder 常写死为 0，
  /// 去重不能交给 libass；引擎重发同一个事件并修正结束时间时，也靠它发现要替换。
  private var identities: [CueIdentity: Int64] = [:]
  /// 上一份引擎快照里的事件行。只和它比较，避免每次重扫已经正常淘汰的历史事件。
  private var lastSnapshot: Set<CueIdentity> = []
  /// 事件行数的兜底上限：超过后且引擎快照已经淘汰了历史事件时，按快照重建一次。
  private let chunkLimit: Int
  /// 兜底清理至少要能回收这么多比例的历史事件，避免为几条事件重建整轨。
  private static let minimumReclaimRatio = 0.25
  private var lastFrameHasImage = false
  /// 上一次已经让调用方清空了画面。没有字幕的时段每帧都会走到这里，清过就不再重复清。
  private var lastFrameWasCleared = false
  /// 晚到的字体要等当前这句结束再应用，存的是 libass 用的整数毫秒；nil 表示没有待应用的字体。
  private var pendingFontApplyAfter: Int64?
  /// 晚到的字体最多等这么久再换：水印、长特效可能横跨整部片，不能让它们一直挡着。
  private static let maximumFontApplyDelay: Double = 3
  /// 待应用字体的最晚时间（毫秒）；只在 `pendingFontApplyAfter` 非 nil 时有意义。
  private var pendingFontApplyDeadline: Int64?
  /// 上一次渲染用掉的时间，画面停在这一刻；判断「当前这句」和往回跳都靠它。
  private var lastRenderTime = Double.nan
  /// 已经加进 libass 的字体。引擎重建时会把 `fontAttachments` 清空再重发同一批字体，
  /// libass 的库不随引擎重建，所以只注入没见过的，避免 10–30MB 的字体重复复制。
  private var injectedFontSignatures: Set<String> = []
  /// [Fonts] 的数据由 libass 从脚本头提取到库里，重建轨道时仍在。只记摘要，不额外保留大脚本。
  private var extractedFontHeaders: Set<SHA256.Digest> = []
  #if TESTING
    var libraryForTesting: OpaquePointer { library }
  #endif
  // libass 的句柄和 track 都只在主线程使用（播放界面和播放器都是主线程），不跨线程传递。

  /// 每次追加事件加一；播放界面据此让 libass 检查当前帧，暂停时新到的事件也能显示。
  private(set) var contentGeneration: UInt64 = 0
  /// 每次换轨或换字体加一；这两件事会改变排版，播放界面要强制重画。
  private(set) var invalidationGeneration: UInt64 = 0
  /// libass 里累积的事件行数，测试用。
  private(set) var appendedChunkCount = 0
  /// 最近一次设置的字幕画布尺寸（像素）。
  private(set) var frameSize = CGSize.zero
  private var croppedInsets = UIEdgeInsets.zero

  init?(chunkLimit: Int = 20_000) {
    guard let library = ass_library_init() else {
      Logger.warning("[Playback] libass 库初始化失败")
      return nil
    }
    guard let renderer = ass_renderer_init(library) else {
      Logger.warning("[Playback] libass 渲染器初始化失败")
      ass_library_done(library)
      return nil
    }
    self.library = library
    self.renderer = renderer
    self.chunkLimit = chunkLimit
    // 默认字体用有中文字形的 PingFang SC；Helvetica 没有中文字形，缺字体时中文字幕会变方框。
    "PingFang SC".withCString { family in
      ass_set_fonts(renderer, nil, family, Int32(ASS_FONTPROVIDER_CORETEXT.rawValue), nil, 1)
    }
  }

  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {
    if let track { ass_free_track(track) }
    ass_renderer_done(renderer)
    ass_library_done(library)
  }

  /// 注册内嵌字体；同一组字体再发布一次时不重复注入。
  ///
  /// 字体通常在首帧之后才到（`readsContainerAttachmentsAtFirstFrame`），这时已经画出来的那一句
  /// 还是 fallback 字形。已经在画的句子不在句中换字形：等这句结束再 `applyFonts()` 重排；
  /// 画面上没有字幕时直接应用。
  func setFonts(_ fonts: [ASSSubtitleFont]) {
    var added = false
    for font in fonts {
      let name = (font.name as NSString).lastPathComponent
      guard !name.isEmpty, !font.data.isEmpty else { continue }
      // 附件名 + 字节数足以识别同一次读取；不对整份字体做哈希，30MB 的字体不必在主线程扫一遍。
      let signature = "\(name)|\(font.data.count)"
      guard injectedFontSignatures.insert(signature).inserted else { continue }
      font.data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        name.withCString { namePointer in
          ass_add_font(library, namePointer, base.assumingMemoryBound(to: CChar.self), Int32(font.data.count))
        }
      }
      added = true
    }
    guard added else { return }
    // 画面上确实有这句字幕时才等它结束；上一帧可能还没把事件画出来。
    if lastFrameHasImage, let end = cueEnd(at: lastRenderTime) {
      let now = Int64((lastRenderTime * 1000).rounded())
      let deadline = now + Int64((Self.maximumFontApplyDelay * 1000).rounded())
      pendingFontApplyDeadline = deadline
      pendingFontApplyAfter = min(pendingFontApplyAfter ?? end, end, deadline)
    } else {
      applyFonts()
    }
  }

  /// `time` 这一刻还在显示的事件里最晚的结束时间（毫秒）；这一刻没有事件时为 nil。
  private func cueEnd(at time: Double) -> Int64? {
    guard time.isFinite else { return nil }
    let now = Int64((time * 1000).rounded())
    var end: Int64?
    for chunk in chunks {
      let chunkEnd = chunk.timecode + chunk.duration
      guard chunk.timecode <= now, now < chunkEnd else { continue }
      end = max(end ?? chunkEnd, chunkEnd)
    }
    return end
  }

  /// `time` 这一刻还在显示、且起点早于 `boundary` 的事件里最晚的结束时间（毫秒）。
  /// 起点正好落在边界的算新的一句，换字体不会改到它已经画出来的样子。
  private func cueEnd(startingBefore boundary: Int64, at time: Double) -> Int64? {
    guard time.isFinite else { return nil }
    let now = Int64((time * 1000).rounded())
    var end: Int64?
    for chunk in chunks {
      let chunkEnd = chunk.timecode + chunk.duration
      guard chunk.timecode < boundary, chunk.timecode <= now, now < chunkEnd else { continue }
      end = max(end ?? chunkEnd, chunkEnd)
    }
    return end
  }

  /// 让 libass 重新挑字体，并把事件重放一遍：已解析的事件不会自己换字形。
  private func applyFonts() {
    pendingFontApplyAfter = nil
    pendingFontApplyDeadline = nil
    "PingFang SC".withCString { family in
      ass_set_fonts(renderer, nil, family, Int32(ASS_FONTPROVIDER_CORETEXT.rawValue), nil, 1)
    }
    replayChunksAfterFontChange()
  }

  /// 换到一条 ASS 轨：新建 track（样式头属于这条轨），把已经拿到的事件都补进去。
  func activate(header: String, events: [ASSSubtitleEvent]) {
    var normalized = header.replacingOccurrences(of: "\0", with: "")
    guard !normalized.isEmpty else {
      deactivate()
      return
    }
    // MKV 的 CodecPrivate 可能止于最后一个 Style，补出 ass_process_chunk 所需的事件格式。
    if !normalized.contains("[Events]") {
      normalized += "\n\n[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
    }
    let bytes = normalized.utf8CString
    var digest = SHA256()
    bytes.withUnsafeBytes { digest.update(bufferPointer: $0) }
    self.header = (bytes, digest.finalize())
    lastRenderTime = .nan
    chunks.removeAll()
    identities.removeAll()
    lastSnapshot = []
    appendedChunkCount = 0
    recreateTrack()
    // 换轨是断点：待应用的字体直接生效，不必再等刚才那句结束。
    if pendingFontApplyAfter != nil { applyFonts() }
    consume(events)
    invalidationGeneration += 1
    lastFrameHasImage = false
    lastFrameWasCleared = false
  }

  /// 当前轨的新快照。引擎发布的是整份保留列表，但没有标记增删：这里按事件行身份去重后追加，
  /// 已淘汰的历史事件留在 libass 里不清理（都在播放头之后），只有结束时间被修正时才整轨重放。
  func consume(_ events: [ASSSubtitleEvent]) {
    guard track != nil else { return }
    var seen = Set<CueIdentity>()
    var incoming: [(identity: CueIdentity, timecode: Int64, duration: Int64, text: String)] = []
    for event in events {
      // 畸形时间戳（NaN / 无穷）会让下面的整数转换直接 trap，宁可丢掉这条事件。
      guard event.start.isFinite, event.end.isFinite else { continue }
      // libass 接受负的起始时间；截到 0 会让「-1 秒到 1 秒」变成「0 秒到 2 秒」。
      let timecode = Int64((event.start * 1000).rounded())
      let duration = Int64(max(0, (event.end - event.start) * 1000).rounded())
      // 引擎一个 cue 里可能拼了同一时刻的多条事件行（每个报文矩形一条），逐条追加。
      for line in event.text.split(separator: "\n", omittingEmptySubsequences: true) {
        let text = String(line)
        let identity = CueIdentity(timecode: timecode, text: text)
        guard seen.insert(identity).inserted else { continue }
        incoming.append((identity, timecode, duration, text))
      }
    }
    // 引擎先修正结束时间、再淘汰过期事件，同一个快照里可能直接看不到这条了：本地还按旧结束时间
    // 就会留下残影。只比较上一份快照和这一份（已经正常淘汰的历史不再重扫），且只处理这一刻本来
    // 还在画面上、却突然消失的事件；向后跳转时快照整批换掉，那些事件都已经不在画面上。
    let snapshot = Set(incoming.map(\.identity))
    let now = lastRenderTime.isFinite ? Int64((lastRenderTime * 1000).rounded()) : 0
    var dropped = false
    var stale: Set<CueIdentity> = []
    for identity in lastSnapshot.subtracting(snapshot) {
      if let duration = identities[identity],
        identity.timecode <= now, now < identity.timecode + duration
      {
        stale.insert(identity)
      }
    }
    if !stale.isEmpty {
      for identity in stale { identities[identity] = nil }
      chunks.removeAll { stale.contains(CueIdentity(timecode: $0.timecode, text: $0.text)) }
      dropped = true
    }
    lastSnapshot = snapshot
    var revised = false
    var added = false
    for line in incoming {
      if let existing = identities[line.identity] {
        guard existing != line.duration else { continue }
        // 引擎修正了已经发布过的结束时间（包括淘汰后重发的旧事件）：替换掉 libass 里的旧事件。
        identities[line.identity] = line.duration
        if let index = chunks.firstIndex(where: {
          $0.timecode == line.identity.timecode && $0.text == line.identity.text
        }) {
          chunks[index].duration = line.duration
        }
        revised = true
        continue
      }
      identities[line.identity] = line.duration
      chunks.append((line.timecode, line.duration, line.text))
      appendChunk(timecode: line.timecode, duration: line.duration, text: line.text)
      added = true
    }
    if revised || dropped {
      rebuildTrack()
    } else if added {
      appendedChunkCount = chunks.count
      contentGeneration += 1
      // 兜底：本地积压超过上限、且能回收足够多的历史事件时，按快照重建一次。
      if chunks.count > chunkLimit {
        let reclaimable = chunks.count - incoming.count
        if reclaimable > 0, Double(reclaimable) >= Double(chunks.count) * Self.minimumReclaimRatio {
          resetToSnapshot(incoming)
        }
      }
    }
  }

  /// 按引擎快照整份重建，丢掉本地积压的历史事件。
  private func resetToSnapshot(
    _ incoming: [(identity: CueIdentity, timecode: Int64, duration: Int64, text: String)]
  ) {
    chunks = incoming.map { ($0.timecode, $0.duration, $0.text) }
    identities = Dictionary(uniqueKeysWithValues: incoming.map { ($0.identity, $0.duration) })
    rebuildTrack()
  }

  /// 清空 track 再按顺序喂一遍：字体变化、结束时间修正和兜底清理都走这里。
  private func rebuildTrack() {
    recreateTrack()
    for chunk in chunks {
      appendChunk(timecode: chunk.timecode, duration: chunk.duration, text: chunk.text)
    }
    appendedChunkCount = chunks.count
    contentGeneration += 1
    invalidationGeneration += 1
    lastFrameHasImage = false
    lastFrameWasCleared = false
  }

  func deactivate() {
    // 待应用的字体留着：切回自带样式时 activate 会直接应用，不能因为中途切走就丢掉。
    lastRenderTime = .nan
    if let track { ass_free_track(track) }
    track = nil
    header = nil
    chunks.removeAll()
    identities.removeAll()
    lastSnapshot = []
    appendedChunkCount = 0
    lastFrameHasImage = false
    lastFrameWasCleared = false
  }

  /// 画面区域（不含黑边）、视频存储尺寸和变形片的像素宽高比，三项都按 libass 的建议设置。
  /// 改过画面比例时，像素宽高比仍传片源的，字不跟着画面拉伸。
  /// 画面被裁切时画布只是看得见的部分：普通对白留在画布里，带定位的特效仍对准画面。
  func setGeometry(
    frameSize: CGSize, storageSize: CGSize, pixelAspect: CGFloat, croppedInsets: UIEdgeInsets = .zero,
    scale: CGFloat
  ) {
    // 非有限尺寸在下面的 Int32 转换处会 trap。
    guard frameSize.width.isFinite, frameSize.height.isFinite, scale.isFinite, scale > 0 else { return }
    let pixels = CGSize(
      width: (frameSize.width * scale).rounded(), height: (frameSize.height * scale).rounded())
    guard pixels.width > 0, pixels.height > 0 else { return }
    let cropped = UIEdgeInsets(
      top: (croppedInsets.top * scale).rounded(), left: (croppedInsets.left * scale).rounded(),
      bottom: (croppedInsets.bottom * scale).rounded(), right: (croppedInsets.right * scale).rounded())
    let changed = pixels != self.frameSize || cropped != self.croppedInsets
    self.frameSize = pixels
    self.croppedInsets = cropped
    if changed {
      ass_set_frame_size(renderer, Int32(pixels.width), Int32(pixels.height))
      // libass 用负的边距表示画面超出画布。
      ass_set_margins(
        renderer, -Int32(cropped.top), -Int32(cropped.bottom), -Int32(cropped.left), -Int32(cropped.right))
      ass_set_use_margins(renderer, cropped == .zero ? 0 : 1)
      lastFrameHasImage = false
      lastFrameWasCleared = false
    }
    if storageSize.width.isFinite, storageSize.height.isFinite,
      storageSize.width > 0, storageSize.height > 0
    {
      ass_set_storage_size(renderer, Int32(storageSize.width.rounded()), Int32(storageSize.height.rounded()))
    }
    if pixelAspect.isFinite, pixelAspect > 0 {
      ass_set_pixel_aspect(renderer, Double(pixelAspect))
    }
  }

  /// 按播放时间渲染一帧。`force` 用在换轨或字体变化之后，即使 libass 判定画面没变也重新取一次。
  func render(at time: Double, force: Bool = false) -> FrameUpdate {
    guard time.isFinite else { return .unchanged }
    var force = force
    let now = Int64((time * 1000).rounded())
    if let boundary = pendingFontApplyAfter {
      // 跳转跨了位置，或者到了这句的结束时间。这里和 libass 一样按整数毫秒比，
      // 免得「2.9996 秒」已经画出了 3000 毫秒开始的下一句、却还要再等一帧才换字体。
      let jumped = abs(time - lastRenderTime) > 1
      if jumped || now >= boundary {
        // 边界这一刻还在显示、但起点早于边界的事件（字体到达后才上屏的标语、水印）：
        // 现在换字体会改到它中间，把边界顺延到它结束；但不超过上限，长事件不能一直挡着。跳转不在此列。
        if !jumped, now < (pendingFontApplyDeadline ?? now),
          let end = cueEnd(startingBefore: boundary, at: time)
        {
          pendingFontApplyAfter = min(end, pendingFontApplyDeadline ?? end)
        } else {
          applyFonts()
          force = true
        }
      }
    }
    lastRenderTime = time
    guard let track else { return cleared(force: force) }
    var changed: Int32 = 0
    guard let images = ass_render_frame(renderer, track, now, &changed) else {
      return cleared(force: force)
    }
    if changed == 0, !force, lastFrameHasImage { return .unchanged }
    guard let frame = Self.compose(images, limit: frameSize) else { return cleared(force: force) }
    lastFrameHasImage = true
    lastFrameWasCleared = false
    return .image(frame)
  }

  /// 画面已经是空的就回 `.unchanged`；`force`（换轨、换字体、新建绘制层）时照常清一次。
  private func cleared(force: Bool) -> FrameUpdate {
    lastFrameHasImage = false
    if lastFrameWasCleared, !force { return .unchanged }
    lastFrameWasCleared = true
    return .cleared
  }

  /// 清掉 track 重来；换轨和换字体都走这里。
  private func recreateTrack() {
    if let track { ass_free_track(track) }
    track = nil
    guard let header, let newTrack = ass_new_track(library) else { return }
    // 真实文件的 ReadOrder 常写死为 0，去重由 `identities` 负责。
    ass_set_check_readorder(newTrack, 0)
    let extract = extractedFontHeaders.insert(header.digest).inserted
    ass_set_extract_fonts(library, extract ? 1 : 0)
    header.bytes.withUnsafeBufferPointer { bytes in
      ass_process_codec_private(newTrack, bytes.baseAddress, Int32(bytes.count - 1))
    }
    track = newTrack
  }

  private func appendChunk(timecode: Int64, duration: Int64, text: String) {
    guard let track else { return }
    text.utf8CString.withUnsafeBufferPointer { bytes in
      ass_process_chunk(track, bytes.baseAddress, Int32(bytes.count - 1), timecode, duration)
    }
  }

  /// 字体换掉后当前这一帧要按新字体重排：清空已排队的事件，再按原顺序喂一遍。
  private func replayChunksAfterFontChange() {
    guard let track, !chunks.isEmpty else { return }
    ass_flush_events(track)
    for chunk in chunks {
      appendChunk(timecode: chunk.timecode, duration: chunk.duration, text: chunk.text)
    }
    invalidationGeneration += 1
    lastFrameHasImage = false
    lastFrameWasCleared = false
  }

  /// 把 libass 的图层链表合成一张图。颜色是 `0xRRGGBBAA`，其中 A 是透明度（255 全透明）。
  private static func compose(_ images: UnsafeMutablePointer<ASS_Image>?, limit: CGSize) -> ASSRenderedFrame? {
    var minX = Int.max
    var minY = Int.max
    var maxX = Int.min
    var maxY = Int.min
    var image: UnsafeMutablePointer<ASS_Image>? = images
    while let current = image {
      let value = current.pointee
      if value.w > 0, value.h > 0 {
        minX = min(minX, Int(value.dst_x))
        minY = min(minY, Int(value.dst_y))
        maxX = max(maxX, Int(value.dst_x) + Int(value.w))
        maxY = max(maxY, Int(value.dst_y) + Int(value.h))
      }
      image = value.next
    }
    guard minX != .max, minY != .max, maxX > minX, maxY > minY else { return nil }

    if limit.width > 0, limit.height > 0 {
      minX = max(0, minX)
      minY = max(0, minY)
      maxX = min(Int(limit.width), maxX)
      maxY = min(Int(limit.height), maxY)
    }
    let width = maxX - minX
    let height = maxY - minY
    guard width > 0, height > 0 else { return nil }

    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    image = images
    while let current = image {
      let value = current.pointee
      image = value.next
      guard value.w > 0, value.h > 0, let bitmap = value.bitmap else { continue }
      let alpha = 255 - Int(value.color & 0xFF)
      guard alpha > 0 else { continue }
      let red = Int((value.color >> 24) & 0xFF)
      let green = Int((value.color >> 16) & 0xFF)
      let blue = Int((value.color >> 8) & 0xFF)
      let originX = Int(value.dst_x) - minX
      let originY = Int(value.dst_y) - minY
      let stride = max(Int(value.stride), Int(value.w))
      let columnStart = max(0, -originX)
      let columnEnd = min(Int(value.w), width - originX)
      let rowStart = max(0, -originY)
      let rowEnd = min(Int(value.h), height - originY)
      guard columnStart < columnEnd, rowStart < rowEnd else { continue }

      for row in rowStart..<rowEnd {
        let sourceRow = row * stride
        let destinationRow = (originY + row) * width
        for column in columnStart..<columnEnd {
          let sourceAlpha = Int(bitmap[sourceRow + column]) * alpha / 255
          guard sourceAlpha > 0 else { continue }
          let index = (destinationRow + originX + column) * 4
          let inverse = 255 - sourceAlpha
          let destinationAlpha = Int(pixels[index + 3])
          // 目标缓冲区是预乘 alpha 的 RGBA。
          pixels[index] = UInt8(clamping: (red * sourceAlpha + Int(pixels[index]) * inverse) / 255)
          pixels[index + 1] = UInt8(clamping: (green * sourceAlpha + Int(pixels[index + 1]) * inverse) / 255)
          pixels[index + 2] = UInt8(clamping: (blue * sourceAlpha + Int(pixels[index + 2]) * inverse) / 255)
          pixels[index + 3] = UInt8(clamping: sourceAlpha + destinationAlpha * inverse / 255)
        }
      }
    }

    let data = Data(pixels)
    guard let provider = CGDataProvider(data: data as CFData),
      let image = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
          .union(.byteOrder32Big),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return nil }

    return ASSRenderedFrame(image: image, frame: CGRect(x: minX, y: minY, width: width, height: height))
  }
}
