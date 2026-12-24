import Foundation

/// 历史按类型分开读，值就是接口里的类型名。
nonisolated enum SubscriptionHistoryType: String, CaseIterable, Identifiable, Sendable {
  case tv = "电视剧"
  case movie = "电影"

  var id: Self { self }
}

/// 一条已完成、移到历史的订阅。
nonisolated struct SubscriptionHistoryRecord: Decodable, Identifiable, Equatable, Sendable {
  /// 历史编号，和订阅编号各编各的，不能混用。
  let id: Int
  let subscribe: Subscribe
  /// 接口给的整条记录。重新订阅和 Web 一样原样交回去，TV 没有解码的设置也不会丢。
  let raw: JSONValue

  /// 接口把 `date` 换成了完成时间。
  var completedDay: String? {
    trimmedNonEmpty([subscribe.date]).flatMap { $0.count >= 10 ? String($0.prefix(10)) : nil }
  }

  init(from decoder: Decoder) throws {
    subscribe = try Subscribe(from: decoder)
    raw = try JSONValue(from: decoder)
    guard let id = subscribe.id, id > 0 else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "订阅历史缺少编号"))
    }
    self.id = id
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.raw == rhs.raw }
}

/// 订阅历史的一页。`receivedCount` 是接口实际给的条数，认不出的也算，用来判断有没有到底。
nonisolated struct SubscriptionHistoryPage: Sendable {
  let records: [SubscriptionHistoryRecord]
  let receivedCount: Int
}

enum SubscriptionHistoryDeletion {
  static let title = "删除记录"
  static let failureMessage = "删除记录失败，请重试"

  static func message(for subscribe: Subscribe) -> String {
    let season = subscribe.type == "电视剧" ? subscribe.season.map { "第 \($0) 季" } ?? "" : ""
    return "《\(subscribe.name)》\(season)会从历史里删除，已经下载的内容不受影响。"
  }
}
