import XCTest

@testable import MoviePilot_TV

final class AppChangelogTests: XCTestCase {
  @MainActor
  func testPublishedCompatibilityManifestContainsTheCurrentExactAppVersion() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("compatibility.json"))
    let document = try XCTUnwrap(
      CompatibilityManifest.supportedDocument(from: data),
      "compatibility.json 的格式、TV 版本号和版本段唯一性必须有效")
    for segment in document.segments {
      let snapshot = try XCTUnwrap(segment.snapshot, "compatibility.json 的 \(segment.tvVersion) 含无效的 MoviePilot 版本")
      XCTAssertFalse(snapshot.versions.contains(where: snapshot.isIncompatible), "\(segment.tvVersion) 的兼容登记与不兼容起点冲突")
    }

    let appVersion = AppVersionInfo.currentAppVersion()
    let entry = try XCTUnwrap(AppChangelog.entries.first)
    XCTAssertEqual(appVersion, entry.version)
    let version = try XCTUnwrap(CompatibilityManifest.TVVersion(appVersion: appVersion))
    let match = try XCTUnwrap(CompatibilityManifest.matchingSegment(in: document, appVersion: version))
    XCTAssertTrue(match.isExact, "发布版本 \(appVersion) 必须有三段精确登记")

    if ProcessInfo.processInfo.environment["MOVIEPILOT_VALIDATE_RELEASE_MANIFEST"] == "1" {
      try XCTContext.runActivity(named: "校验新发布清单包含更新说明中的 MoviePilot 版本") { _ in
        let expected = try XCTUnwrap(MoviePilotVersion(entry.compatibleMoviePilotVersion))
        let versions = try XCTUnwrap(match.segment.snapshot?.versions)
        XCTAssertTrue(versions.contains(expected), "发布版本 \(appVersion) 的精确段必须登记 \(expected)")
      }
    }
  }

  func testHistoryContainsEveryPublishedVersionAndCompatibilityBaseline() {
    let expectedVersions = [
      "v1.0.0", "v0.102.0", "v0.101.0", "v0.100.2", "v0.100.1", "v0.100.0", "v0.99.1", "v0.99.0", "v0.4.2", "v0.4.1", "v0.4.0",
      "v0.3.9", "v0.3.8", "v0.3.7", "v0.3.6", "v0.3.5", "v0.3.4", "v0.3.3", "v0.3.2", "v0.3.1",
      "v0.3.0", "v0.2.0", "v0.1.2", "v0.1.1", "v0.1.0",
    ]
    let expectedCompatibility = [
      "v3.4.2", "v3.4.2", "v3.4.0", "v3.3.7", "v3.3.3", "v3.3.0", "v3.2.14", "v3.2.9", "v3.2.3", "v3.1.9", "v3.1.4", "v3.0.4",
      "v2.15.6", "v2.15.6", "v2.15.6", "v2.14.6", "v2.14.4", "v2.14.0", "v2.13.14", "v2.13.2",
      "v2.10.9", "v2.9.13", "v2.9.13", "v2.9.13", "v2.9.7",
    ]

    XCTAssertEqual(AppChangelog.entries.map(\.version), expectedVersions)
    XCTAssertEqual(
      AppChangelog.entries.map(\.compatibleMoviePilotVersion),
      expectedCompatibility
    )
    XCTAssertEqual(AppChangelog.entries[11].highlights, ["兼容 MoviePilot 后端 v3.0.4。"])
    XCTAssertTrue(AppChangelog.entries[13].highlights.contains(
      "降低 77% 内存占用，减少 MoviePilot-TV 或其他 App 因内存压力被系统终止的情况。"
    ))
    XCTAssertFalse(AppChangelog.entries[12].highlights.contains("兼容 MoviePilot 后端 v2.15.6。"))
    XCTAssertFalse(AppChangelog.entries[13].highlights.contains("兼容 MoviePilot 后端 v2.15.6。"))
    XCTAssertTrue(AppChangelog.entries[14].highlights.contains("兼容 MoviePilot 后端 v2.15.6。"))
    XCTAssertTrue(AppChangelog.entries[14].highlights.contains("探索页兼容 MoviePilot 探索来源插件。"))
    XCTAssertTrue(AppChangelog.entries[14].highlights.contains("支持 AniList 媒体来源。"))
    XCTAssertTrue(AppChangelog.entries[15].highlights.contains("兼容 MoviePilot 后端 v2.14.6。"))
    XCTAssertTrue(AppChangelog.entries[16].highlights.contains("兼容 MoviePilot 后端 v2.14.4。"))
    XCTAssertFalse(AppChangelog.entries[21].highlights.contains("兼容 MoviePilot 后端 v2.9.13。"))
    XCTAssertFalse(AppChangelog.entries[22].highlights.contains("兼容 MoviePilot 后端 v2.9.13。"))
    XCTAssertTrue(AppChangelog.entries[23].highlights.contains("兼容 MoviePilot 后端 v2.9.13。"))
    XCTAssertFalse(AppChangelog.entries[24].highlights.contains("兼容 MoviePilot 后端 v2.9.7。"))
  }

  func testLatestReleaseMatchesApprovedV100Notes() throws {
    let entry = try XCTUnwrap(AppChangelog.entries.first)
    XCTAssertEqual(entry.version, "v1.0.0")
    XCTAssertEqual(entry.releaseDate, "2027-01-01")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.4.2")
    XCTAssertEqual(entry.highlights, [
      "新增「直播」页，可以看电视频道，支持录制和回看。",
      "分发协议改为 GPL-3.0。",
    ])
    XCTAssertEqual(entry.updates.count, 3)
    XCTAssertEqual(entry.fixes.count, 1)
    XCTAssertEqual(entry.optimizations.count, 0)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "1.0.0"))
  }

  func testV01020ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.102.0"))
    XCTAssertEqual(entry.version, "v0.102.0")
    XCTAssertEqual(entry.releaseDate, "2027-01-01")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.4.2")
    XCTAssertEqual(entry.highlights, [
      "新增蓝光原盘播放，可以查找并播放 NAS 上的原盘。",
      "详情页新增「预告」，可以播放本地或 YouTube 预告片。",
      "新增「我的收藏」，可以收藏影片，并标为已看或未看。",
      "新增媒体库详情页，没识别出的剧集可以选季选集播放。",
    ])
    XCTAssertEqual(entry.updates.count, 33)
    XCTAssertEqual(entry.fixes.count, 8)
    XCTAssertEqual(entry.optimizations.count, 15)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.102.0"))
  }

  func testV01010ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.101.0"))
    XCTAssertEqual(entry.version, "v0.101.0")
    XCTAssertEqual(entry.releaseDate, "2026-12-30")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.4.0")
    XCTAssertEqual(entry.highlights, [
      "新增多账号，设置、搜索记录和播放记忆各自保存。",
      "新增 MoviePilot 中转播放，支持 Plex、Jellyfin、飞牛等服务器，普通账号可用。",
      "订阅页新增「日历」和「历史」，媒体库页可以按库浏览和筛选。",
      "优化焦点移动和页面动画，换行、快速移动和打开详情页更顺畅。",
    ])
    XCTAssertEqual(entry.updates.count, 33)
    XCTAssertEqual(entry.fixes.count, 12)
    XCTAssertEqual(entry.optimizations.count, 21)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.101.0"))
  }

  func testV01002ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.100.2"))
    XCTAssertEqual(entry.version, "v0.100.2")
    XCTAssertEqual(entry.releaseDate, "2026-12-19")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.3.7")
    XCTAssertEqual(entry.highlights, [
      "播放器新增自动选择音轨和字幕，默认显示简体中文字幕。",
      "支持 Emby 上的 STRM 文件，可以直接播放。",
    ])
    XCTAssertEqual(entry.updates.count, 2)
    XCTAssertEqual(entry.fixes.count, 3)
    XCTAssertEqual(entry.optimizations.count, 3)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.100.2"))
  }

  func testV01001ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.100.1"))
    XCTAssertEqual(entry.version, "v0.100.1")
    XCTAssertEqual(entry.releaseDate, "2026-12-12")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.3.3")
    XCTAssertEqual(entry.highlights, [
      "支持 Emby 外挂字幕，可在字幕菜单里选择。",
      "新增「1080P 超分」和「无损环绕声」两项播放设置。",
    ])
    XCTAssertEqual(entry.updates.count, 6)
    XCTAssertEqual(entry.fixes.count, 10)
    XCTAssertEqual(entry.optimizations.count, 12)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.100.1"))
  }

  func testV0100ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.100.0"))
    XCTAssertEqual(entry.version, "v0.100.0")
    XCTAssertEqual(entry.releaseDate, "2026-12-05")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.3.0")
    XCTAssertEqual(entry.highlights, [
      "新增默认打开 TMDB 详情页，可看豆瓣短评和推荐。",
      "推荐页和探索页新增调整顺序，可按喜好排列内容。",
      "单集试看新增默认规则，优先挑选做种多、画质好的资源。",
      "设置页新增 App 更新提示，发现新版本时可前往下载。",
    ])
    XCTAssertEqual(entry.updates.count, 13)
    XCTAssertEqual(entry.fixes.count, 14)
    XCTAssertEqual(entry.optimizations.count, 11)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.100.0"))
  }

  func testV0991ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.99.1"))
    XCTAssertEqual(entry.version, "v0.99.1")
    XCTAssertEqual(entry.releaseDate, "2026-11-26")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.2.14")
    XCTAssertEqual(entry.highlights, ["兼容 MoviePilot 后端 v2.15.6 至 v3.2.14。"])
    XCTAssertTrue(entry.updates.isEmpty)
    XCTAssertEqual(entry.fixes.count, 4)
    XCTAssertTrue(entry.optimizations.isEmpty)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.99.1"))
  }

  func testV099ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.99.0"))
    XCTAssertEqual(entry.version, "v0.99.0")
    XCTAssertEqual(entry.releaseDate, "2026-11-21")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.2.9")
    XCTAssertEqual(entry.highlights, [
      "兼容 MoviePilot 后端 v2.15.6 至 v3.2.9。",
      "新增应用内播放，可直接播放 Emby 上的电影和剧集。",
      "剧集详情新增单集卡片，可浏览每一集并按集播放。",
      "未入库的单集可以一键下载，入库后即可播放。",
      "媒体库页新增「继续观看」。",
    ])
    XCTAssertEqual(entry.updates.count, 7)
    XCTAssertEqual(entry.fixes.count, 2)
    XCTAssertEqual(entry.optimizations.count, 8)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertNotNil(AppChangelog.entry(for: "0.99.0"))
  }

  func testV042ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.4.2"))
    XCTAssertEqual(entry.version, "v0.4.2")
    XCTAssertEqual(entry.releaseDate, "2026-11-03")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.2.3")
    XCTAssertEqual(entry.highlights, [
      "兼容 MoviePilot 后端 v3.0.4 至 v3.2.3。",
      "媒体详情页新增豆瓣短评与影评。",
      "修复 Apple TV 主屏推荐在真机上无法更新、退回静态图的问题。",
    ])
    XCTAssertEqual(entry.updates, [
      "媒体详情页新增「短评 / 影评」区块：MoviePilot v3.2.1 及以上、带豆瓣 ID 的电影和电视剧可以查看豆瓣短评与影评；默认显示短评，短评为空时自动显示影评。",
    ])
    XCTAssertEqual(entry.fixes, [
      "修复 Apple TV 主屏推荐在真机上无法更新、退回静态图的问题。",
      "修复 Apple TV 真机无法保存本机日志的问题。",
      "修复豆瓣等非 TMDB 来源的媒体详情页按钮行过宽、TMDB 跳转按钮折成两行的问题。",
    ])
    XCTAssertEqual(entry.optimizations, [
      "编辑已有订阅并修改身份（类型、来源、季或剧集组等）时，MoviePilot v3.2.0 及以上会在保存前提示进度、优先级和搜索状态会被清空，可以取消。",
      "媒体详情页的演员与职员合并为同一行，用胶囊切换，切换后按需加载。",
      "人物简介、版本更新历史、日志详情和整理历史详情改为统一的大屏阅读面板，长内容可以分页翻看。",
    ])
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(
      entry.fixes.filter { !entry.highlights.contains($0) }
        .allSatisfy { !message.contains($0) }
    )
  }

  func testV041ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.4.1"))
    XCTAssertEqual(entry.version, "v0.4.1")
    XCTAssertEqual(entry.releaseDate, "2026-10-23")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.1.9")
    XCTAssertEqual(entry.highlights, [
      "兼容 MoviePilot 后端 v3.0.4 至 v3.1.9。",
      "新增字幕搜索与下载。",
      "手动整理支持引用链接。",
    ])
    XCTAssertEqual(entry.updates, [
      "搜索页、媒体详情、首页长按和媒体菜单可以搜索字幕并下载。设置页可以单独选择字幕的默认搜索站点。搜索过程中可以停止并查看已收到的结果。",
      "手动整理在 MoviePilot v3.1.9 及以上可以选择引用链接，整理历史里也会显示。",
      "添加下载可以选择媒体类型。",
    ])
    XCTAssertEqual(entry.fixes, [
      "修复 AI 整理在服务暂时不可用时只显示「AI 整理失败」、看不到具体原因的问题。",
    ])
    XCTAssertTrue(entry.optimizations.isEmpty)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(entry.updates.allSatisfy { !message.contains($0) })
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
  }

  func testV040ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.4.0"))
    XCTAssertEqual(entry.version, "v0.4.0")
    XCTAssertEqual(entry.releaseDate, "2026-10-11")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.1.4")
    XCTAssertEqual(entry.highlights, [
      "兼容 MoviePilot 后端 v3.1.4。",
      "新增 Apple TV 主屏推荐，支持直接进入影片详情。",
      "设置页新增本机日志查看。",
      "支持向后兼容已登记的 MoviePilot 版本，最低为 v3.0.4。",
    ])
    XCTAssertEqual(entry.updates.count, 3)
    XCTAssertEqual(entry.fixes.count, 8)
    XCTAssertEqual(entry.optimizations.count, 3)
    let message = AppChangelog.updateNoticeMessage(for: entry)
    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertFalse(message.contains("分页"))
    XCTAssertFalse(message.contains("停止搜索"))
  }

  func testV039ReleaseMatchesApprovedNotes() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "v0.3.9"))

    XCTAssertEqual(entry.version, "v0.3.9")
    XCTAssertEqual(entry.releaseDate, "2026-09-18")
    XCTAssertEqual(entry.compatibleMoviePilotVersion, "v3.0.4")
    XCTAssertEqual(entry.highlights, [
      "兼容 MoviePilot 后端 v3.0.4。",
    ])
    XCTAssertEqual(entry.fixes, [
      "对齐 MoviePilot v3.0.4 的媒体数据、订阅编辑、站点与规则组保存等接口行为。",
      "修复搜索词空白和年份识别导致的最佳匹配排序异常。",
      "修复重复发起整理预览时可能展示旧结果的问题，并增强 SSE 进度连接恢复能力。",
      "修复状态页遇到后端可选字段缺失时整页无法刷新的问题。",
    ])
    XCTAssertEqual(entry.optimizations, [
      "订阅设置支持折叠基础选项，减少配置页面的滚动负担。",
      "人物图片按实际显示尺寸下采样，改善详情页内存占用。",
      "完善缺图占位、国家/季信息与转移失败原因的显示。",
    ])
    XCTAssertTrue(entry.updates.isEmpty)
  }

  func testUpdateNoticeIsShownOnceAndOnlyForANewerVersion() throws {
    let suiteName = "AppChangelogTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    XCTAssertNil(AppChangelog.pendingUpdate(appVersion: "v0.3.7", defaults: defaults), "新安装的没有更新过")
    XCTAssertNil(AppChangelog.pendingUpdate(appVersion: "v0.3.7", defaults: defaults))
    let notice = try XCTUnwrap(AppChangelog.pendingUpdate(appVersion: "v0.3.8", defaults: defaults))
    XCTAssertEqual(notice.version, "v0.3.8")
    AppChangelog.markPresented(notice, defaults: defaults)
    XCTAssertNil(AppChangelog.pendingUpdate(appVersion: "v0.3.8", defaults: defaults))

    defaults.set("v0.3.9", forKey: AppChangelog.presentedVersionKey)
    XCTAssertNil(AppChangelog.pendingUpdate(appVersion: "v0.3.9", defaults: defaults))
    XCTAssertNil(AppChangelog.pendingUpdate(appVersion: "v0.3.8", defaults: defaults))
  }

  func testUpdateNoticeOnlyUsesHighlightsAndPointsToFullHistory() throws {
    let entry = try XCTUnwrap(AppChangelog.entry(for: "0.3.9"))
    let message = AppChangelog.updateNoticeMessage(for: entry)

    XCTAssertTrue(entry.highlights.allSatisfy { message.contains($0) })
    XCTAssertTrue(message.contains("设置 > 关于 > 版本更新历史"))
    XCTAssertTrue(entry.fixes.allSatisfy { !message.contains($0) })
  }
}
