#if MPTV_YOUTUBE_IN_APP
import Foundation

/// 只在播放这支预告时使用 YouTube 返回的临时字幕地址。
nonisolated struct YouTubeTrailerCaptions: Decodable, Sendable {
  enum Result: Sendable {
    case unavailable
    case failed
    case loaded(label: String, cues: [TimedSubtitle])
  }

  private struct Language: Decodable { let languageCode: String }

  private struct Track: Decodable {
    let baseUrl: String
    let languageCode: String
    let kind: String?
    let isTranslatable: Bool?

    var language: String? { TrackFeatures.language(languageCode) }
    var automatic: Bool { kind == "asr" }

    var label: String {
      let name = switch language {
      case "zh-Hans": "简体中文"
      case "zh-Hant": "繁体中文"
      case "zh": "中文"
      case "yue": "粤语"
      default: Locale(identifier: "zh-Hans").localizedString(forLanguageCode: languageCode) ?? "原文"
      }
      return automatic ? "\(name) · 自动生成" : name
    }

    func components(for video: TrailerVideoID) -> URLComponents? {
      guard let url = URL(string: baseUrl, encodingInvalidCharacters: false),
        url.scheme == "https", url.host() == "www.youtube.com", url.path(percentEncoded: true) == "/api/timedtext",
        url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false), let items = components.queryItems,
        items.filter({ $0.name == "v" }).map(\.value) == [video.value],
        items.filter({ $0.name == "lang" }).map(\.value) == [languageCode], language != nil,
        !items.contains(where: { $0.name == "fmt" || $0.name == "tlang" })
      else { return nil }
      return components
    }
  }

  private struct TrackList: Decodable {
    let captionTracks: [LossyDecodable<Track>]
    let translationLanguages: [LossyDecodable<Language>]?
  }
  private let playerCaptionsTracklistRenderer: TrackList

  @concurrent
  func load(for video: TrailerVideoID, preference: TrackSettings.Subtitle, using resolver: YouTubeTrailerResolver) async -> Result {
    let list = playerCaptionsTracklistRenderer
    guard !list.captionTracks.isEmpty else { return .unavailable }
    let tracks = list.captionTracks.compactMap { entry -> (track: Track, components: URLComponents)? in
      guard let track = entry.value, let components = track.components(for: video) else { return nil }
      return (track, components)
    }
    func rank(_ track: Track) -> Int? {
      TrackSelectionPolicy.languageMatchRank(track.language, for: preference.language, includesCantoneseInChinese: true)
    }
    let preferred = tracks.compactMap { entry in
      rank(entry.track).map { (track: entry.track, components: entry.components, rank: $0) }
    }.sorted {
      if $0.rank != $1.rank { return $0.rank < $1.rank }
      return !$0.track.automatic && $1.track.automatic
    }
    let others = tracks.filter { rank($0.track) == nil }.sorted {
      if $0.track.automatic != $1.track.automatic { return !$0.track.automatic }
      return $0.track.language == "en" && $1.track.language != "en"
    }

    // 最多取两条匹配首选语言的字幕，再尝试翻译和原文。
    var choices: [(components: URLComponents, track: Track, translation: String?)] =
      preferred.prefix(2).map { ($0.components, $0.track, nil) }
    let targets = list.translationLanguages?.compactMap { $0.value?.languageCode } ?? []
    let languages = switch preference {
    case .simplified: ["zh-Hans", "zh-Hant", "zh"]
    case .traditional: ["zh-Hant", "zh-Hans", "zh"]
    default: [preference.language]
    }
    if let source = others.first(where: { $0.track.isTranslatable == true }),
      let target = languages.first(where: targets.contains) {
      choices.append((source.components, source.track, target))
      choices.append((source.components, source.track, nil))
    }
    if let original = others.first, original.components != choices.last?.components {
      choices.append((original.components, original.track, nil))
    }

    for choice in choices {
      guard !Task.isCancelled else { return .failed }
      var components = choice.components
      appendPercentEncodedQueryParams(to: &components, params: ["fmt": "json3", "tlang": choice.translation])
      guard let url = components.url,
        let response: TimedText = try? await resolver.read(URLRequest(url: url), semantics: .read) else { continue }
      let cues = response.cues(automatic: choice.track.automatic)
      if !cues.isEmpty {
        let label = choice.translation.map {
          ($0.hasPrefix("zh") ? "中文" : preference.rawValue) + " · 自动翻译"
        } ?? choice.track.label
        return .loaded(label: label, cues: cues)
      }
    }
    return .failed
  }

  private struct TimedText: Decodable {
    struct Event: Decodable {
      struct Segment: Decodable { let utf8: String }
      let tStartMs: Double
      let dDurationMs: Double
      let segs: [Segment]
    }
    let events: [LossyDecodable<Event>]

    func cues(automatic: Bool) -> [TimedSubtitle] {
      let lines = events.compactMap { entry -> (start: Double, end: Double, text: String)? in
        guard let event = entry.value, event.tStartMs >= 0, event.dDurationMs > 0,
          let text = event.segs.map(\.utf8).joined().nilIfBlank else { return nil }
        return (event.tStartMs / 1000, (event.tStartMs + event.dDurationMs) / 1000, text)
      }.sorted { $0.start < $1.start }
      return lines.indices.map { index in
        let line = lines[index]
        // 自动字幕的滚动窗口常覆盖下一句。手工字幕保留多人的重叠对白。
        let end = automatic && index + 1 < lines.count ? min(line.end, lines[index + 1].start) : line.end
        return TimedSubtitle(start: line.start, end: end, content: .text(
          .init(id: index, spans: [.init(text: line.text)], alignment: nil, position: nil)))
      }
    }
  }
}
#endif
