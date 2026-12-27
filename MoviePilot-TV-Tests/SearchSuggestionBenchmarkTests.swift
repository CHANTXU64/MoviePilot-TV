import Darwin
import Foundation
import XCTest
@testable import MoviePilot_TV

/// 默认只验证满额时的查询、淘汰和账号隔离。单跑本套件时可用 TEST_RUNNER_MEASURE_SEARCH_JSON=1 采样。
@MainActor
final class SearchSuggestionBenchmarkTests: XCTestCase {
  private let measuring = ProcessInfo.processInfo.environment["MEASURE_SEARCH_JSON"] == "1"

  private struct Memory: Sendable {
    let footprint: UInt64
    let resident: UInt64
    let heap: UInt64

    static func read() -> Self {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
      let status = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      var stats = malloc_statistics_t()
      malloc_zone_statistics(nil, &stats)
      return Self(footprint: status == KERN_SUCCESS ? info.phys_footprint : 0,
                  resident: info.resident_size, heap: UInt64(stats.size_in_use))
    }

    var summary: String {
      String(format: "footprint=%.2f rss=%.2f heap=%.2f", Double(footprint) / 1048576,
             Double(resident) / 1048576, Double(heap) / 1048576)
    }
  }

  private func measurePhase(_ phase: String, perform: () async throws -> Void) async throws {
    guard measuring else { return try await perform() }
    let sample = Task.detached {
      var high = Memory.read()
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(5))
        let value = Memory.read()
        high = Memory(footprint: max(high.footprint, value.footprint),
                      resident: max(high.resident, value.resident), heap: max(high.heap, value.heap))
      }
      return high
    }
    defer { sample.cancel() }
    let start = Date()
    try await perform()
    let ms = -start.timeIntervalSinceNow * 1000
    sample.cancel()
    let high = await sample.value
    try await Task.sleep(for: .milliseconds(40))
    print("JSON_PERF \(phase) ms=\(ms) endMiB \(Memory.read().summary) peakMiB \(high.summary)")
  }

  /// 分块生成，避免基线包含一整套预建索引。每条都带一个含汉字的别名。
  private func seed(_ url: URL, account: String) throws {
    try Data(#"{"version":2,"tiers":["#.utf8).write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    let titles = ["流浪地球", "银河英雄传说", "星际旅行", "The Long Journey", "沙丘"]
    var i = 0
    for tier in SuggestionTier.allCases {
      try handle.write(contentsOf: Data((i == 0 ? "[" : ",[").utf8))
      for row in 0..<tier.capacity {
        let name = "\(titles[i % titles.count]) \(account)\(i)"
        let line = #"{"name":"\#(name)","original":"Original \#(account) 片名 title \#(i)","person":false}"#
        try handle.write(contentsOf: Data(((row == 0 ? "" : ",") + line).utf8))
        i += 1
      }
      try handle.write(contentsOf: Data("]".utf8))
    }
    try handle.write(contentsOf: Data("]}".utf8))
  }

  func testUnchangedLatestBatchDoesNotRewriteFullPartition() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SearchSuggestionStore(storageURL: root, flushDelayNanoseconds: 60_000_000_000)
    let file = try XCTUnwrap(store.fileURL(for: "A"))
    try seed(file, account: "A")
    await store.prepare(accountKey: "A")
    let batch = (0..<30).compactMap { SuggestionName("最近添加第\($0)部") }
    store.collect(batch, tier: .discovery, accountKey: "A")
    await store.persistNow()
    let saved = try Data(contentsOf: file)
    func fileNumber() throws -> UInt64 {
      let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
      return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    // 每轮等到落盘结束，等价于两次轮询间隔超过延迟写盘时间。原子替换会换文件编号。
    let rounds = measuring ? 30 : 2
    var writes = 0
    var elapsed = 0.0
    for _ in 0..<rounds {
      let before = try fileNumber()
      let start = ContinuousClock.now
      store.collect(batch, tier: .discovery, accountKey: "A")
      await store.persistNow()
      let duration = start.duration(to: .now).components
      elapsed += Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
      if try fileNumber() != before { writes += 1 }
    }
    if measuring {
      print("JSON_PERF unchanged rounds=\(rounds) writes=\(writes) bytes_per_file=\(saved.count) elapsed_ms=\(elapsed)")
    }
    XCTAssertEqual(writes, 0)
    XCTAssertEqual(try Data(contentsOf: file), saved)

    let before = try fileNumber()
    store.collect(Array(batch.reversed()), tier: .discovery, accountKey: "A")
    await store.persistNow()
    XCTAssertNotEqual(try fileNumber(), before)
    let reopened = SearchSuggestionStore(storageURL: root)
    await reopened.prepare(accountKey: "A")
    XCTAssertEqual(reopened.snapshot(accountKey: "A").matches("最近添加").first, batch.last?.name)
  }

  func testFullPartitions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SearchSuggestionStore(storageURL: root, flushDelayNanoseconds: 60_000_000_000)
    let file = try XCTUnwrap(store.fileURL(for: "A"))
    try seed(file, account: "A")
    try seed(XCTUnwrap(store.fileURL(for: "B")), account: "B")
    XCTAssertEqual(SuggestionTier.allCases.map(\.capacity), [2000, 4000, 3000, 1000])
    XCTAssertEqual(SearchSuggestionStore.maximumCount, 10_000)
    if measuring { print("JSON_PERF baselineMiB \(Memory.read().summary)") }
    try await measurePhase("load") {
      store.activate("A")
      await store.prepare(accountKey: "A")
    }
    XCTAssertEqual(store.diskReadAttempts, 1)
    XCTAssertEqual(store.snapshot(accountKey: "A").rows.reduce(0) { $0 + $1.count }, 10_000)
    try await measurePhase("queries") {
      for query in ["星", "地球", "旅程", "long", "无匹配", "original", "title 9999"] {
        var times: [Double] = []
        for _ in 0..<(measuring ? 10 : 1) {
          let start = measuring ? Date() : nil
          let names = await store.snapshot(accountKey: "A").lookup(query, people: true, history: [])
          if let start { times.append(-start.timeIntervalSinceNow * 1000) }
          XCTAssertEqual(names.count, ["无匹配", "旅程"].contains(query) ? 0 : query == "title 9999" ? 1 : 10)
        }
        guard measuring else { continue }
        let sorted = times.sorted()
        let median = (sorted[4] + sorted[5]) / 2
        print("JSON_PERF query=\(query) median_ms=\(median) max_ms=\(sorted[9])")
      }
    }
    let batch = (0..<30).compactMap { SuggestionName("新片名 \($0)") }
    try await measurePhase("evict30") {
      store.collect(batch, tier: .personal, accountKey: "A")
    }
    try await measurePhase("write") { await store.persistNow() }
    if measuring {
      print("JSON_PERF bytes=\(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)")
    }
    try await measurePhase("switch") {
      store.activate("B")
      await store.prepare(accountKey: "B")
      // 两个账号独立读写，B 读完时 A 可能还在等待释放。
      try await store.waitForReleaseInTests("A")
    }
    XCTAssertEqual(store.diskReadAttempts, 2)
    XCTAssertTrue(store.hasRecords(accountKey: "B"))
    store.activate("A")
    await store.prepare(accountKey: "A")
    XCTAssertEqual(store.snapshot(accountKey: "A").matches("新片").count, 10)
    let persisted = store.snapshot(accountKey: "A")
    XCTAssertTrue(persisted.matches("title 1999").isEmpty, "一级末尾最旧的一批应当被淘汰")
    XCTAssertEqual(persisted.matches("title 2000"), ["Original A 片名 title 2000"], "不能挤掉第二级")
    XCTAssertEqual(persisted.matches("title 0"), ["Original A 片名 title 0"])
  }
}
