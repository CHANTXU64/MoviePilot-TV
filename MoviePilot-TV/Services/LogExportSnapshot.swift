import Foundation

nonisolated struct LogExportSnapshot: Sendable {
  struct Request: Sendable {
    let store: PersistentLogStore
    let query: LogQuery
    let timeZone: TimeZone
    let filters: String

    @concurrent
    func load() async throws -> LogExportSnapshot {
      try Task.checkCancellation()
      let result = await store.records(matching: query)
      try Task.checkCancellation()
      guard !result.records.isEmpty else {
        throw Failure(issues: result.storageIssues)
      }
      return try LogExportSnapshot(request: self, result: result)
    }
  }

  private struct Failure: LocalizedError {
    let issues: Set<LogStorageIssue>

    var errorDescription: String? {
      guard !issues.isEmpty else { return "当前时间和级别下没有日志，请调整筛选条件。" }
      let reason = issues.contains(.readFailed) ? "日志读取失败，请重试。" : "当前筛选范围内没有可导出的日志。"
      guard let warning = LogDisplayFormatting.storageMessage(issues.subtracting([.readFailed])) else { return reason }
      return "\(reason)\n\(warning)"
    }
  }

  let summary: String
  let warning: String?
  let filename: String
  let text: String

  private init(request: Request, result: LogQueryResult) throws {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = request.timeZone
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    let start = request.query.startDate.map(formatter.string) ?? "不限"
    let end = request.query.endDate.map(formatter.string) ?? "不限"
    summary = "\(request.filters) · \(result.records.count) 条"
    warning = LogDisplayFormatting.storageMessage(result.storageIssues)
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var document = """
      MoviePilot-TV \(AppVersionInfo.currentAppVersion()) (\(build)) · tvOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
      \(start) 至 \(end)
      \(summary)
      """
    if let warning { document += "\n\(warning)" }
    for record in result.records {
      try Task.checkCancellation()
      var entry = "\n\n[\(formatter.string(from: record.timestamp))] [\(record.level.prefix)] "
      entry += "\(record.fileName):\(record.line) \(record.function)\n\(record.message)"
      if let metadata = record.metadata, !metadata.isEmpty {
        entry += "\nmetadata"
        for (key, value) in metadata.sorted(by: { $0.key < $1.key }) {
          entry += "\n  \(key): \(value)"
        }
      }
      if entry.utf8.contains(13) {
        entry = entry.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
          .replacingOccurrences(of: "\r", with: "\n", options: .literal)
      }
      document += entry
    }
    document += "\n"
    text = document
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    filename = "MoviePilot-TV-\(formatter.string(from: request.query.endDate ?? Date())).txt"
  }
}
