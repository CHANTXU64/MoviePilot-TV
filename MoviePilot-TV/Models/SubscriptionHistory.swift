import Foundation

/// 历史按类型分开读，值就是接口里的类型名。
nonisolated enum SubscriptionHistoryType: String, Sendable {
  case tv = "电视剧"
  case movie = "电影"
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

enum SubscriptionHistoryDeletion {
  static let title = "删除记录"
  static let failureMessage = "删除记录失败，请重试"

  static func message(for card: SubscriptionCardItem) -> String {
    let season = card.isMovie ? "" : card.seasonText ?? ""
    return "《\(card.subscribe.name)》\(season)\(card.isTrial ? "的试看" : "")会从历史里删除，已经下载的内容不受影响。"
  }
}
