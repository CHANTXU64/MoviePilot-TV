import Foundation

/// 订阅日历的临时数据，在接入 MoviePilot 接口前用来看界面效果。
///
/// 日期都相对「今天」生成，任何一天打开都能看到昨天、今天、明天和后面几周的更新；
/// 覆盖了同一天多部、同一天多集、已入库 / 部分入库 / 未入库、未播出、电影上映和缺海报几种情况。
/// 接入接口后整个文件删掉。
nonisolated enum SubscribeCalendarPreviewData {
  private struct Show {
    let id: Int
    let title: String
    let mediaType: String
    let season: Int?
    let poster: String?
    /// 已入库集数；`libraryEpisodes` 不为空时以它为准。
    let libraryEpisodeCount: Int
    let libraryEpisodes: [Int]
    /// 相对今天的天数 → 当天播出的集号和集名。
    let airings: [(offset: Int, episodes: [Int], title: String?)]
  }

  private static func tmdbPoster(_ path: String) -> String {
    "https://image.tmdb.org/t/p/original/\(path)"
  }

  private static var shows: [Show] {
    [
      Show(
        id: 9001, title: "龙之家族", mediaType: "电视剧", season: 3,
        poster: tmdbPoster("w5iFwPk6h9fv3zxLN2QkxVEVyBw.jpg"),
        libraryEpisodeCount: 2, libraryEpisodes: [],
        airings: [
          (-14, [1], "示例集名一"), (-7, [2], "示例集名二"), (0, [3], "示例集名三"),
          (7, [4], nil), (14, [5], nil), (21, [6], nil),
        ]),
      Show(
        id: 9002, title: "人生切割术", mediaType: "电视剧", season: 3,
        poster: tmdbPoster("s69hd1WlHYuE4XmAlIm7iAIhuTo.jpg"),
        libraryEpisodeCount: 2, libraryEpisodes: [1, 2],
        airings: [(-9, [1, 2], nil), (-2, [3], nil), (5, [4], nil), (12, [5], nil)]),
      Show(
        id: 9003, title: "星期三", mediaType: "电视剧", season: 3,
        poster: tmdbPoster("tKPZy6BVWBjcIMr39cGNZ0zB3ko.jpg"),
        libraryEpisodeCount: 2, libraryEpisodes: [1, 2],
        airings: [(0, [1, 2, 3, 4], nil), (28, [5, 6, 8], nil)]),
      Show(
        id: 9004, title: "安多", mediaType: "电视剧", season: 3,
        poster: tmdbPoster("dA4jdE0UyItgHd7chT0jIxoA2Wd.jpg"),
        libraryEpisodeCount: 8, libraryEpisodes: [],
        airings: [(-1, [7], "示例集名七"), (0, [8], "示例集名八"), (6, [9], nil)]),
      Show(
        id: 9005, title: "最后生还者", mediaType: "电视剧", season: 3,
        poster: tmdbPoster("ydyTjqxZsPlcFSTBNY2INYrmEvk.jpg"),
        libraryEpisodeCount: 0, libraryEpisodes: [],
        airings: [(1, [1], "示例集名"), (8, [2], nil), (15, [3], nil)]),
      Show(
        id: 9006, title: "示例剧集（无海报）", mediaType: "电视剧", season: 1,
        poster: nil,
        libraryEpisodeCount: 0, libraryEpisodes: [],
        airings: [(2, [1], nil), (9, [2], nil)]),
      Show(
        id: 9007, title: "阿凡达：火与烬", mediaType: "电影", season: nil,
        poster: tmdbPoster("ngV9meip3kKZhqCofRPmM7jMZzs.jpg"),
        libraryEpisodeCount: 0, libraryEpisodes: [],
        airings: [(11, [], nil)]),
      Show(
        id: 9008, title: "沙丘2", mediaType: "电影", season: nil,
        poster: tmdbPoster("aYKyogZGZmrdn5QdEzPvViBkkVZ.jpg"),
        libraryEpisodeCount: 0, libraryEpisodes: [],
        airings: [(-4, [], nil)]),
    ]
  }

  static func events(today: SubscribeCalendarDay) -> [SubscribeCalendarEvent] {
    shows.flatMap { show in
      show.airings.map { airing in
        let airDay = today.adding(days: airing.offset)
        return SubscribeCalendarEvent(
          id: "\(show.id)-\(airDay.year)-\(airDay.month)-\(airDay.day)",
          subscribeID: show.id,
          title: show.title,
          mediaType: show.mediaType,
          season: show.season,
          episodeNumbers: airing.episodes,
          episodeTitle: airing.title,
          airDay: airDay,
          posterPath: show.poster,
          libraryState: .resolve(
            episodeNumbers: airing.episodes,
            libraryEpisodeCount: show.libraryEpisodeCount,
            libraryEpisodeNumbers: show.libraryEpisodes)
        )
      }
    }
  }
}
