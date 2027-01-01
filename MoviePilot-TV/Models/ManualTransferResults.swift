import Foundation

nonisolated struct TransferTargetQuery: Encodable, Hashable {
  let logids: [Int]
  let target_storage: String?
}

nonisolated struct MatchedTransferTarget: Decodable, Equatable {
  let target_storage: String?
  let target_path: String?
  let transfer_type: String?
  let scrape: Bool?
  let library_type_folder: Bool?
  let library_category_folder: Bool?
}

nonisolated struct ManualTransferSubmission: Decodable {
  struct Item: Decodable {
    enum State: String, Decodable {
      case accepted, completed, skipped, failed
      case retryWait = "retry_wait"
      case manualReview = "manual_review"

      var label: String {
        switch self {
        case .accepted: "已加入队列"
        case .completed: "已完成"
        case .skipped: "已跳过"
        case .failed: "失败"
        case .retryWait: "等待后台重试"
        case .manualReview: "等待人工复核"
        }
      }
    }

    let state: State
    let source: String?
    let target: String?
    let target_dir: String?
    let overwrite_skipped: Bool?
    let message: String?
    let failure_stage: String?
    let recovery_action: String?
  }

  let items: [Item]
}

/// 没有逐文件明细的旧版只能确认这条请求是否受理。
struct TransferSubmissionResult {
  let success: Bool
  let message: String?
  let items: [ManualTransferSubmission.Item]

  var accepted: Bool {
    hasUnfinishedItems || items.contains { $0.state == .completed }
  }

  /// 逐文件判断，部分受理和没有明细的旧版成功回执也不能证明文件已入库。
  var hasUnfinishedItems: Bool {
    items.isEmpty ? success : items.contains { [.accepted, .retryWait, .manualReview].contains($0.state) }
  }

  var fullyQueued: Bool {
    success && items.allSatisfy { $0.state == .accepted || $0.state == .completed }
  }
}
