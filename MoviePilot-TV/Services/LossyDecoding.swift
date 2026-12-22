/// 数组里单个元素坏掉时只丢弃该元素。
nonisolated struct LossyDecodable<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: Decoder) throws {
    value = try? Value(from: decoder)
  }

  /// 读必需的数组字段。数组非空但没有一个有效元素时，整份数据无法识别。
  static func decodeArray<Key: CodingKey>(in container: KeyedDecodingContainer<Key>, forKey key: Key) throws -> [Value] {
    let entries = try container.decode([Self].self, forKey: key)
    return try validValues(entries, codingPath: container.codingPath + [key])
  }

  static func validValues(_ entries: [Self], codingPath: [any CodingKey] = []) throws -> [Value] {
    let values = entries.compactMap(\.value)
    guard entries.isEmpty || !values.isEmpty else {
      throw DecodingError.dataCorrupted(.init(codingPath: codingPath, debugDescription: "数组中的元素全部无法解码"))
    }
    return values
  }
}

extension LossyDecodable: Sendable where Value: Sendable {}
