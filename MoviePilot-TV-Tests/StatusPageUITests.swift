import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class StatusPageUITests: XCTestCase {
  // MARK: - ActionRow 宽度收缩与行高

  func testActionRowTrailingInsetOnlyAppliesWhenActiveWithActions() {
    XCTAssertEqual(
      ActionRow<EmptyView, EmptyView>.resolvedTrailingInset(
        isRowActive: false, hasActions: true, measuredActionsWidth: 280),
      0
    )
    XCTAssertEqual(
      ActionRow<EmptyView, EmptyView>.resolvedTrailingInset(
        isRowActive: true, hasActions: false, measuredActionsWidth: 280),
      0
    )
    XCTAssertEqual(
      ActionRow<EmptyView, EmptyView>.resolvedTrailingInset(
        isRowActive: true, hasActions: true, measuredActionsWidth: 280),
      280
    )
    XCTAssertEqual(
      ActionRow<EmptyView, EmptyView>.resolvedTrailingInset(
        isRowActive: true, hasActions: true, measuredActionsWidth: -10),
      0
    )
  }

  func testActionRowLayoutHeightMatchesContentWithAndWithoutProgressBar() {
    let rowWithoutBar = ActionRow(
      actions: [
        ActionDescriptor(id: "delete", title: "删除", icon: AppSymbol.delete, role: .destructive) {}
      ]
    ) { _ in
      VStack(alignment: .leading, spacing: 10) {
        Text("测试任务")
          .font(.callout.bold())
        Text("说明文本")
          .font(.caption2)
      }
      .padding(.horizontal, 26)
      .padding(.vertical, 20)
    }

    let rowWithBar = ActionRow(
      actions: [
        ActionDescriptor(id: "delete", title: "删除", icon: AppSymbol.delete, role: .destructive) {}
      ]
    ) { _ in
      VStack(alignment: .leading, spacing: 10) {
        Text("测试任务")
          .font(.callout.bold())
        Text("说明文本")
          .font(.caption2)
      }
      .padding(.horizontal, 26)
      .padding(.vertical, 20)
    } progressBar: {
      StatusProgressBar(fraction: 0.65, tint: .green, height: 5)
    }

    let sizeWithoutBar = UIHostingController(rootView: rowWithoutBar)
      .sizeThatFits(in: CGSize(width: 1700, height: 400))
    let sizeWithBar = UIHostingController(rootView: rowWithBar)
      .sizeThatFits(in: CGSize(width: 1700, height: 400))

    // 进度条叠在主卡片底部内侧，不额外撑高行高。
    XCTAssertGreaterThan(sizeWithoutBar.height, 0)
    XCTAssertEqual(sizeWithBar.height, sizeWithoutBar.height, accuracy: 0.5)
  }

  func testActionButtonKeepsItsWidthWhenBatchSubtitleAppears() {
    func width(_ title: String, _ subtitle: String?) -> CGFloat {
      let button = ActionButton(
        descriptor: ActionDescriptor(id: "a", title: title, subtitle: subtitle, icon: AppSymbol.delete) {})
      return UIHostingController(rootView: button)
        .sizeThatFits(in: CGSize(width: 1700, height: 400)).width
    }

    // 多选后按钮多出第二行，但不变宽，左侧正文就不会再缩短。
    for title in ["AI 自动整理", "重新整理", "删除"] {
      XCTAssertEqual(width(title, "批量 3"), width(title, nil), accuracy: 0.5, title)
      XCTAssertEqual(width(title, "批量 99"), width(title, nil), accuracy: 0.5, title)
    }
  }

  // MARK: - 仪表盘存储占比与警戒级别

  func testStorageRatioIsNilWhenUnavailableOrInvalid() {
    XCTAssertNil(StatusDashboardMetrics.storageRatio(for: nil))

    let zeroTotal = Storage(total_storage: 0, used_storage: 0)
    XCTAssertNil(StatusDashboardMetrics.storageRatio(for: zeroTotal))

    let negativeTotal = Storage(total_storage: -100, used_storage: 10)
    XCTAssertNil(StatusDashboardMetrics.storageRatio(for: negativeTotal))
  }

  func testStorageMetricsClampRatioAndClassifySeverity() {
    let normal = Storage(total_storage: 1000, used_storage: 624)
    XCTAssertEqual(StatusDashboardMetrics.storageRatio(for: normal) ?? -1, 0.624, accuracy: 0.0001)
    XCTAssertEqual(StatusDashboardMetrics.storageSeverity(for: 0.624), .normal)

    XCTAssertEqual(StatusDashboardMetrics.storageSeverity(for: 0.89), .normal)
    XCTAssertEqual(StatusDashboardMetrics.storageSeverity(for: 0.90), .warning)
    XCTAssertEqual(StatusDashboardMetrics.storageSeverity(for: 0.95), .critical)

    let overflow = Storage(total_storage: 1000, used_storage: 1200)
    XCTAssertEqual(StatusDashboardMetrics.storageRatio(for: overflow), 1.0)
    XCTAssertEqual(StatusDashboardMetrics.storageSeverity(for: 1.0), .critical)

    let underflow = Storage(total_storage: 1000, used_storage: -50)
    XCTAssertEqual(StatusDashboardMetrics.storageRatio(for: underflow), 0.0)
  }

  // MARK: - 下载任务进度格式化

  func testDownloadTaskProgressMetricsHandleBoundsAndNil() {
    XCTAssertNil(DownloadTaskRowMetrics.progressFraction(nil))
    XCTAssertNil(DownloadTaskRowMetrics.progressFraction(0))
    XCTAssertNil(DownloadTaskRowMetrics.progressFraction(-5))
    XCTAssertEqual(DownloadTaskRowMetrics.progressFraction(42.5) ?? -1, 0.425, accuracy: 0.0001)
    XCTAssertEqual(DownloadTaskRowMetrics.progressFraction(120), 1.0)

    XCTAssertNil(DownloadTaskRowMetrics.progressText(nil))
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(0), "0%")
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(-1), "0%")
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(68.4), "68%")
    // 没下完的任务不显示成 100%。
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(99.97), "99%")
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(100), "100%")
    XCTAssertEqual(DownloadTaskRowMetrics.progressText(130), "100%")
  }
}
