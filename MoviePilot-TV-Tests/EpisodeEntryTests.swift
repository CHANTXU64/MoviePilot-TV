import XCTest

@testable import MoviePilot_TV

/// 详情页每集的入口：卡片状态、按下与长按、单集面板。纯逻辑，不涉及界面和网络。
final class EpisodeEntryTests: XCTestCase {
  private func trial(
    _ progress: EpisodeTrialProgress? = nil, subscriptionID: Int? = nil, followingDownload: Bool = false,
    cancelRequested: Bool = false, otherEpisode: Int? = nil, starting: Bool = false
  ) -> EpisodeTrialSnapshot {
    EpisodeTrialSnapshot(
      progress: progress, subscriptionID: subscriptionID, isFollowingDownload: followingDownload,
      isCancelRequested: cancelRequested, otherEpisodeInSeason: otherEpisode, isStarting: starting)
  }

  private func entry(
    _ availability: EpisodeAvailability?, trial: EpisodeTrialSnapshot = EpisodeTrialSnapshot(),
    block: EpisodeTrialBlock? = nil, canCancel: Bool = true, checking: Bool = false
  ) -> EpisodeEntry {
    EpisodeEntry(
      availability: availability, isCheckingAvailability: checking, trial: trial, trialBlock: block,
      canCancelTrial: canCancel)
  }

  // MARK: 按下与播放键

  func testEarlyStreamingRequiresCurrentOfferAndYieldsToLibraryPlayback() {
    var snapshot = trial(.downloading(progress: 42), followingDownload: true)
    let id = UUID()
    snapshot.streamID = id
    let active = entry(.notOnServer, trial: snapshot)
    XCTAssertEqual(active.primaryAction, .stream(id))
    XCTAssertEqual(active.playPauseAction, .stream(id))
    XCTAssertEqual(active.panel.buttons, [.stream(id)])
    XCTAssertTrue(active.accessibilityStatus?.contains("边下边播") == true)
    let ready = entry(.playable(server: "客厅"), trial: snapshot)
    XCTAssertEqual(ready.primaryAction, .play)
    XCTAssertEqual(ready.panel.buttons, [.play])
    snapshot.isCancelRequested = true
    XCTAssertEqual(entry(.notOnServer, trial: snapshot).primaryAction, .openPanel)
  }

  func testCachedLibraryCandidateKeepsCurrentTrialOfferUntilLibraryPlaybackIsConfirmed() {
    var snapshot = trial(.downloading(progress: 42), followingDownload: true)
    let id = UUID()
    snapshot.streamID = id
    for checking in [true, false] {
      let candidate = EpisodeAvailability.cached(server: "客厅", checking: checking)
      let item = entry(candidate, trial: snapshot)
      guard case .trialInProgress(let indicator) = item.cardStatus else { return XCTFail("应显示试看进度") }
      XCTAssertTrue(indicator.canStream)
      XCTAssertEqual(indicator.fraction, 0.42)
      XCTAssertEqual(item.accessibilityStatus, "试看中，可以边下边播，按下播放，42%")
      XCTAssertEqual(item.primaryAction, .stream(id))
      XCTAssertEqual(item.playPauseAction, .stream(id))
      XCTAssertEqual(item.panel.buttons, [.stream(id)])

      var expired = snapshot
      expired.streamID = nil
      let waiting = entry(candidate, trial: expired)
      XCTAssertEqual(waiting.accessibilityStatus, "试看中，下载中，42%")
      XCTAssertEqual(waiting.primaryAction, .openPanel)
      XCTAssertEqual(waiting.playPauseAction, .openPanel)
      XCTAssertTrue(waiting.panel.buttons.isEmpty)
    }
    let confirmed = entry(.playable(server: "客厅"), trial: snapshot)
    XCTAssertEqual(confirmed.cardStatus, .playable)
    XCTAssertEqual(confirmed.primaryAction, .play)
    XCTAssertEqual(confirmed.playPauseAction, .play)
    XCTAssertEqual(confirmed.panel.buttons, [.play])
  }

  func testReadyRingKeepsDownloadFractionAndFillsDuringOrganization() {
    func indicator(_ snapshot: EpisodeTrialSnapshot) -> EpisodeEntry.TrialIndicator? {
      guard case .trialInProgress(let progress) = entry(.notOnServer, trial: snapshot).cardStatus else { return nil }
      return progress
    }
    for progress in [EpisodeTrialProgress.waitingForOrganization, .organizing, .waitingForLibrary] {
      var snapshot = trial(progress, followingDownload: true)
      XCTAssertEqual(indicator(snapshot)?.fraction, 1)
      XCTAssertEqual(indicator(snapshot)?.canStream, false)
      snapshot.streamID = UUID()
      XCTAssertEqual(indicator(snapshot)?.fraction, 1)
      XCTAssertEqual(indicator(snapshot)?.canStream, true)
    }
    var active = trial(.downloading(progress: 32, remainingSeconds: 800, speed: "2 MB/s"))
    active.streamID = UUID()
    XCTAssertEqual(indicator(active)?.fraction, 0.32)
    XCTAssertEqual(indicator(active)?.label, "边下边播")
  }

  func testPlayableEpisodePlaysOnSelectAndOffersPlayInThePanel() {
    let playable = entry(.playable(server: "客厅"))
    XCTAssertEqual(playable.primaryAction, .play)
    XCTAssertEqual(playable.cardStatus, .playable)
    XCTAssertNil(playable.notPlayableMessage)
    XCTAssertEqual(playable.panel.buttons, [.play])
    XCTAssertEqual(playable.panel.headline, "可以播放")
    XCTAssertEqual(playable.panel.detail, "在“客厅”上")
  }

  func testHistoryCheckKeepsPlayBadgeButAnnouncesOnlyTheCurrentStatus() {
    let preview = EpisodeAvailability.cached(server: "客厅", checking: true)
    let checking = entry(preview)
    let confirmed = entry(.playable(server: "客厅"))
    XCTAssertEqual(checking.cardStatus, .playable)
    XCTAssertEqual(checking.cardStatus, confirmed.cardStatus)
    XCTAssertEqual(checking.accessibilityStatus, preview.message)
    XCTAssertTrue(checking.accessibilityStatus?.contains("正在核对这一集") == true)
    XCTAssertEqual(confirmed.accessibilityStatus, "可以播放")
    XCTAssertFalse(checking.isPlayable)
    XCTAssertFalse(checking.canStartTrial)

    let failed = entry(.cached(server: "客厅", checking: false))
    XCTAssertEqual(failed.cardStatus, .attention)
    XCTAssertTrue(failed.accessibilityStatus?.contains("暂时无法确认这一集") == true)
    XCTAssertEqual(failed.primaryAction, .openPanel)
    XCTAssertEqual(failed.panel.buttons, [.recheck])
  }

  func testHistoryCheckDoesNotReplaceTrialProgressOnTheCard() {
    let item = entry(.cached(server: "客厅", checking: true), trial: trial(.downloading(progress: 42)))
    XCTAssertEqual(item.cardStatus, .trialInProgress(.init(label: "下载中", percentage: 42, stage: .download)))
    XCTAssertEqual(item.accessibilityStatus, "试看中，下载中，42%")
  }

  func testEpisodeNotOnServerOpensThePanelAndOffersTrial() {
    let missing = entry(.notOnServer)
    XCTAssertEqual(missing.primaryAction, .openPanel)
    XCTAssertNil(missing.cardStatus, "不在库是常态，卡片上不标")
    XCTAssertEqual(missing.panel.buttons, [.startTrial(isRetry: false)])
    XCTAssertEqual(missing.panel.headline, "服务器上没有这一集")
    XCTAssertEqual(missing.panel.detail, "试看下载的文件会留在媒体库里")
    XCTAssertFalse(missing.panel.proceedsDespiteWarning, "确认没有：按钮就叫「试看」")
    XCTAssertEqual(missing.notPlayableMessage, EpisodeAvailability.notOnServerMessage)
  }

  func testTrialIsNotOfferedWhenTheServerCouldNotBeChecked() {
    for availability in [EpisodeAvailability.failed("连不上“客厅”"), .unidentifiable(.missingEpisodeID)] {
      let unsure = entry(availability)
      XCTAssertFalse(unsure.canStartTrial, "\(availability)")
      XCTAssertEqual(unsure.panel.trialNote, "确认服务器上没有这一集后才能试看", "\(availability)")
      XCTAssertEqual(unsure.panel.message, availability.statusText?.joined, "\(availability)")
      XCTAssertEqual(unsure.panel.tone, .caution, "\(availability)")
    }
    let failed = entry(.failed("连不上“客厅”")).panel
    XCTAssertEqual(failed.buttons, [.recheck, .trialUnavailable(isRetry: false)], "读取失败，重查可能查成")
    XCTAssertEqual(failed.defaultButtonIndex, 0)
    // 缺编号是 MoviePilot 的集列表没给，重新检查只会再读一遍服务器，按了不会有变化。
    let unidentified = entry(.unidentifiable(.missingEpisodeID)).panel
    XCTAssertEqual(unidentified.buttons, [.trialUnavailable(isRetry: false)])
    XCTAssertEqual(unidentified.defaultButtonIndex, 0, "只有用不了的「试看」时焦点也给它，按下说明原因")
    XCTAssertNil(entry(.failed("连不上")).cardStatus, "读取失败在行头提示一次，不盖在每张卡上")
    XCTAssertEqual(entry(.unidentifiable(.missingEpisodeID)).cardStatus, .attention)
  }

  // MARK: 有认不出是哪一集的文件

  func testUnidentifiedFilesOnTheServerStillAllowATrialAfterExplainingInThePanel() {
    // 服务器上有文件认不出是哪一集，这一集可能就在里面：角上照样提示，但不把这一集挡住；
    // 先在面板里说明再给「试看」。
    let unmatched = entry(.unmatched(server: "客厅"))
    XCTAssertEqual(unmatched.cardStatus, .attention)
    XCTAssertTrue(unmatched.canStartTrial)
    XCTAssertEqual(unmatched.primaryAction, .openPanel)
    XCTAssertEqual(unmatched.panel.buttons, [.startTrial(isRetry: false), .recheck])
    XCTAssertEqual(unmatched.panel.headline, "这一集可能已经入库")
    XCTAssertEqual(unmatched.panel.detail, "有文件认不出是哪一集，刷新元数据后再检查")
    XCTAssertTrue(unmatched.panel.proceedsDespiteWarning, "按钮写「仍要试看」")
    XCTAssertEqual(unmatched.notPlayableMessage, EpisodeAvailability.unmatchedMessage(server: "客厅"))
    XCTAssertEqual(unmatched.accessibilityStatus, EpisodeAvailability.unmatchedMessage(server: "客厅"))
  }

  func testUnidentifiedFilesKeepTheExplanationWhateverTheTrialState() {
    let note = "这一集可能已经入库。有文件认不出是哪一集，刷新元数据后再检查"
    let unaired = entry(.unmatched(server: "客厅"), block: .notAired("2099-01-01"))
    XCTAssertEqual(unaired.panel.message, note + "。这一集 2099-01-01 播出，播出后才能试看")
    XCTAssertEqual(unaired.panel.buttons, [.recheck, .trialUnavailable(isRetry: false)], "能按的在上，灰着的在下")
    XCTAssertNil(unaired.panel.trialNote, "说明里已经写了原因")
    XCTAssertEqual(unaired.panel.defaultButtonIndex, 0, "焦点给能按的「重新检查」")

    let blocked = entry(.unmatched(server: "客厅"), trial: trial(otherEpisode: 3))
    XCTAssertEqual(blocked.panel.message, note + "。这一季的第 3 集正在试看，结束后才能试看这一集")
    XCTAssertEqual(blocked.panel.buttons, [.recheck, .trialUnavailable(isRetry: false)])

    let failed = entry(.unmatched(server: "客厅"), trial: trial(.unavailable("MoviePilot 拒绝创建试看订阅")))
    XCTAssertEqual(failed.panel.message, note + "。MoviePilot 拒绝创建试看订阅")
    XCTAssertEqual(failed.panel.buttons, [.startTrial(isRetry: true), .recheck])

    let ended = entry(.unmatched(server: "客厅"), trial: trial(.concluded(.noEligibleResource)))
    XCTAssertEqual(
      ended.panel.message, note + "。没有找到符合试看规则的资源，可以在设置里调整试看订阅规则后重新试看",
      "上一次试看结束了，重新试看前也要先说明")
    XCTAssertEqual(ended.panel.buttons, [.startTrial(isRetry: true), .recheck])

    let unsupported = entry(.unmatched(server: "客厅"), block: .unsupported("试看需要管理员账号"))
    XCTAssertFalse(unsupported.canStartTrial)
    XCTAssertEqual(unsupported.panel.message, EpisodeAvailability.unmatchedMessage(server: "客厅"))
    XCTAssertEqual(unsupported.panel.buttons, [.recheck, .trialUnavailable(isRetry: false)])
    XCTAssertEqual(unsupported.panel.trialNote, "试看需要管理员账号")
  }

  func testUnsupportedOrUnairedEpisodesShowADisabledTrialWithTheReason() {
    // 用不了也把「试看」灰着放在面板里，让用户知道有这个功能、缺的是什么。
    let unsupported = entry(.notOnServer, block: .unsupported("试看需要 MoviePilot v3.2.10 或更高版本"))
    XCTAssertEqual(unsupported.panel.buttons, [.trialUnavailable(isRetry: false)])
    XCTAssertEqual(unsupported.panel.trialNote, "试看需要 MoviePilot v3.2.10 或更高版本")
    XCTAssertEqual(unsupported.panel.defaultButtonIndex, 0, "只有用不了的「试看」时焦点也给它，按下说明原因")
    XCTAssertEqual(unsupported.panel.message, EpisodeAvailability.notOnServerMessage)

    let unaired = entry(.notOnServer, block: .notAired("2099-01-01"))
    XCTAssertEqual(unaired.panel.buttons, [.trialUnavailable(isRetry: false)])
    XCTAssertNil(unaired.panel.trialNote, "说明里已经写了播出日期")
    XCTAssertEqual(unaired.panel.message, "服务器上没有这一集。这一集 2099-01-01 播出，播出后才能试看")
  }

  func testUnsupportedReasonTellsTheUserWhatIsMissing() {
    let reason = EpisodeTrialAvailability.unavailableReason
    XCTAssertNil(reason(true, BackendVersion("v3.2.10")))
    XCTAssertEqual(reason(false, BackendVersion("v3.2.10")), "普通账号试看需要 MoviePilot v3.3.2 或更高版本")
    XCTAssertNil(reason(false, BackendVersion("v3.3.2")))
    XCTAssertEqual(reason(true, BackendVersion("v3.2.9")), "试看需要 MoviePilot v3.2.10 或更高版本")
    XCTAssertEqual(reason(true, BackendVersion(nil)), "试看需要 MoviePilot v3.2.10 或更高版本", "读不出版本按不支持")
    XCTAssertEqual(reason(false, BackendVersion(nil)), "正在核实 MoviePilot 版本")
  }

  func testEndedTrialThatCannotBeRetriedKeepsADisabledRetryButton() {
    let ended = entry(.notOnServer, trial: trial(.concluded(.noEligibleResource), otherEpisode: 4))
    XCTAssertEqual(ended.panel.buttons, [.trialUnavailable(isRetry: true)])
    XCTAssertEqual(ended.panel.trialNote, "这一季的第 4 集正在试看，结束后才能试看这一集")
  }

  func testWithoutInAppPlaybackThePanelOnlyShowsTheOverview() {
    let none = entry(nil, block: .unsupported(EpisodeTrialAvailability.requirementMessage))
    XCTAssertEqual(none.primaryAction, .openPanel)
    XCTAssertNil(none.panel.message)
    XCTAssertEqual(none.panel.buttons, [])
    XCTAssertNil(none.cardStatus)
  }

  func testCheckingAvailabilityIsExplainedOnPlayPause() {
    let checking = entry(nil, checking: true)
    XCTAssertEqual(checking.notPlayableMessage, "正在检查这一集能不能播放")
    XCTAssertEqual(checking.panel.message, "正在检查")
    XCTAssertEqual(checking.panel.buttons, [])
  }

  // MARK: 试看进行中

  func testTrialInProgressShowsTheStageOnTheCardAndInThePanel() {
    let downloading = entry(.notOnServer, trial: trial(.downloading(progress: 42), subscriptionID: 81))
    XCTAssertEqual(
      downloading.cardStatus,
      .trialInProgress(EpisodeEntry.TrialIndicator(label: "下载中", percentage: 42, stage: .download)))
    XCTAssertEqual(downloading.panel.buttons, [.cancelTrial(subscriptionID: 81)])
    XCTAssertEqual(downloading.panel.detail, "正在下载 42%，下完还要整理和入库才能播放")
    XCTAssertFalse(downloading.canStartTrial)
    XCTAssertEqual(downloading.accessibilityStatus, "试看中，下载中，42%")
    XCTAssertEqual(downloading.notPlayableMessage, "正在下载 42%，下完还要整理和入库才能播放", "按播放键时说明还要多久、还差哪几步")
  }

  func testThePanelSaysWhatIsLeftSoDownloadedIsNotMistakenForPlayable() {
    // 面板不列整个流程，只写现在这一步，和后面还要经过什么才能播。
    let searching = entry(.notOnServer, trial: trial(.searching, subscriptionID: 81))
    XCTAssertEqual(searching.panel.detail, "正在搜索资源，找到后还要下载、整理和入库才能播放")

    let unknownProgress = entry(.notOnServer, trial: trial(.downloading(progress: nil)))
    XCTAssertEqual(unknownProgress.panel.detail, "正在下载，下完还要整理和入库才能播放")

    XCTAssertEqual(
      unknownProgress.cardStatus,
      .trialInProgress(EpisodeEntry.TrialIndicator(label: "下载中", percentage: nil, stage: .download)),
      "下载器没给百分比时只显示下载中")
    XCTAssertFalse(unknownProgress.canStartTrial)

    let waiting = entry(.notOnServer, trial: trial(.waitingForOrganization, subscriptionID: 81))
    XCTAssertEqual(
      waiting.cardStatus, .trialInProgress(EpisodeEntry.TrialIndicator(label: "等待整理", percentage: 100, stage: .organize)))
    XCTAssertEqual(waiting.panel.detail, "等 MoviePilot 整理，整理完还要入库才能播放")

    let organizing = entry(.notOnServer, trial: trial(.organizing))
    XCTAssertEqual(organizing.panel.detail, "MoviePilot 正在整理，整理完还要入库才能播放")

    let library = entry(.notOnServer, trial: trial(.waitingForLibrary))
    XCTAssertEqual(library.panel.detail, "已经整理好，在等媒体服务器入库")
    XCTAssertEqual(library.panel.buttons, [], "订阅已删、只在跟下载时没有可取消的")
  }

  func testCardLabelsSayWhichStepTheTrialIsAt() {
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.searching))?.label, "搜索资源中")
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.submissionUnconfirmed))?.label, "正在确认进度")
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.cancelling))?.label, "正在取消试看")
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.downloading(progress: 42)))?.label, "下载中", "没有速度时不估时间")
  }

  func testOnlyEligibleStreamShowsEarlyPlaybackHint() {
    var snapshot = trial(.downloading(progress: 42), subscriptionID: 81)
    snapshot.canStreamEarly = true
    XCTAssertEqual(entry(.notOnServer, trial: snapshot).panel.detail, "正在下载 42%，可提前播放时会显示「边下边播」")
  }

  func testDownloadShowsETAOnCardAndPanelWithoutPromisingPlayback() {
    let downloading = entry(.notOnServer, trial: trial(.downloading(progress: 42, remainingSeconds: 725), subscriptionID: 81))
    XCTAssertEqual(
      downloading.cardStatus,
      .trialInProgress(EpisodeEntry.TrialIndicator(label: "下载还需约 13 分钟", percentage: 42, stage: .download)))
    XCTAssertEqual(downloading.panel.detail, "正在下载 42%，还需约 13 分钟，下完还要整理和入库才能播放")
    XCTAssertEqual(downloading.accessibilityStatus, "试看中，下载还需约 13 分钟，42%")
    var snapshot = trial(.downloadingResource(progress: 42, remainingSeconds: 59), followingDownload: true)
    snapshot.hasEpisodeProgress = true
    snapshot.canStreamEarly = true
    let waiting = entry(.notOnServer, trial: snapshot)
    XCTAssertEqual(waiting.panel.detail, "本集已下载 42%，还需不到 1 分钟，这一集可提前播放时会显示「边下边播」")
    snapshot.streamID = UUID()
    let ready = entry(.notOnServer, trial: snapshot)
    XCTAssertTrue(ready.panel.detail?.contains("下载还需不到 1 分钟") == true)
    XCTAssertTrue(ready.accessibilityStatus?.contains("可以边下边播") == true)
    XCTAssertNil(trial(.downloading(progress: 100, remainingSeconds: 99)).downloadEstimate)
  }

  func testRemainingTimeUsesRecentDownloadProgress() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    XCTAssertNil(eta.record(progress: 40, now: start))
    XCTAssertNil(eta.record(progress: 45, now: start.addingTimeInterval(20)), "刚开始样本太少，先不估")
    // 60 秒下了 10%，还剩 50%：约 300 秒。
    XCTAssertEqual(eta.record(progress: 50, now: start.addingTimeInterval(60)), 300)
    XCTAssertNil(eta.record(progress: 50, now: start.addingTimeInterval(150)), "只剩近期没动过的样本，估不出来")
    XCTAssertNil(eta.record(progress: 100, now: start.addingTimeInterval(180)), "已经下完")
  }

  func testRemainingTimeAppearsWhenPolledFasterThanThePercentageUpdates() {
    // 页面每 3 秒刷新，资源包的百分比每 10 秒才跳一个刻度、下载速度一直为正：相同的读数不能当成停顿，剩余时间要能估出来。
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    var firstEstimateAt: Int?
    var lastEstimate: Int?
    for second in stride(from: 0, through: 240, by: 3) {
      let percent = 10 + Double(second / 10)
      lastEstimate = eta.record(progress: percent, now: start.addingTimeInterval(TimeInterval(second)))
      if lastEstimate != nil, firstEstimateAt == nil { firstEstimateAt = second }
      if firstEstimateAt != nil { XCTAssertNotNil(lastEstimate, "估出来以后不再消失（第 \(second) 秒）") }
    }
    XCTAssertNotNil(firstEstimateAt)
    XCTAssertLessThanOrEqual(firstEstimateAt ?? .max, 45, "和 10 秒刷新时一样，半分钟多一点就能估出来")
  }

  func testPauseCheckUsesTheLatestProgressBetweenSamples() {
    // 样本至少隔 10 秒才记一个，界面上的进度会比最后一个样本新：暂停判断要拿最新看到的进度比，
    // 否则在新进度上短暂停住时会清掉估算器，恢复后要重新攒样本。
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    XCTAssertNil(eta.record(progress: 10, now: start))
    _ = eta.record(progress: 11, now: start.addingTimeInterval(12))
    _ = eta.record(progress: 12, now: start.addingTimeInterval(24))
    let estimate = eta.record(progress: 13, now: start.addingTimeInterval(36))
    XCTAssertNotNil(estimate)
    XCTAssertEqual(eta.record(progress: 14, now: start.addingTimeInterval(39)), estimate, "不到 10 秒不记样本，沿用上次的估计")
    XCTAssertEqual(eta.lastProgress, 14, "暂停判断按最新看到的进度")
    eta.notePaused(now: start.addingTimeInterval(45))
    eta.notePaused(now: start.addingTimeInterval(60))
    XCTAssertNotNil(eta.record(progress: 15, now: start.addingTimeInterval(63)), "恢复下载时剩余时间马上还在")
  }

  func testProgressGoingBackBelowTheLatestReadingResetsTheEstimate() {
    // 样本是 40%，界面已经走到 45%，随后退回 42%（重新校验）：退回要按最近一次看到的进度判断，不能沿用旧的剩余时间。
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    XCTAssertNil(eta.record(progress: 30, now: start))
    _ = eta.record(progress: 35, now: start.addingTimeInterval(12))
    let estimate = eta.record(progress: 40, now: start.addingTimeInterval(36))
    XCTAssertNotNil(estimate)
    XCTAssertEqual(eta.record(progress: 45, now: start.addingTimeInterval(39)), estimate)
    XCTAssertNil(eta.record(progress: 42, now: start.addingTimeInterval(42)), "进度退回，重新攒样本")
  }

  func testRemainingTimeExcludesObservedPauses() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    XCTAssertNil(eta.record(progress: 50, now: start))
    // 36 秒下了 10%，还剩 40%：144 秒。
    XCTAssertEqual(eta.record(progress: 60, now: start.addingTimeInterval(36)), 144)
    // 暂停 40 秒后恢复、进度还没动：暂停不算下载耗时，仍是 144 秒，不涨到 304 秒。
    XCTAssertEqual(eta.record(progress: 60, now: start.addingTimeInterval(76)), 144)
    // 第二段同样 36 秒下了 10%：72 秒有效下载时间，还剩 30%：108 秒。
    XCTAssertEqual(eta.record(progress: 70, now: start.addingTimeInterval(112)), 108)
  }

  func testRemainingTimeExcludesPauseObservedBeforeProgressAdvanced() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var eta = EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: 1_000)
    XCTAssertNil(eta.record(progress: 50, now: start))
    XCTAssertEqual(eta.record(progress: 60, now: start.addingTimeInterval(36)), 144)
    // 暂停期间服务多次看到零速、进度没动；恢复时进度已经前进到 70%。
    eta.notePaused(now: start.addingTimeInterval(56))
    eta.notePaused(now: start.addingTimeInterval(76))
    // 扣掉观测到的 40 秒停顿：有效下载 72 秒下了 20%，还剩 30%：108 秒。
    XCTAssertEqual(eta.record(progress: 70, now: start.addingTimeInterval(112)), 108)
  }

  func testRemainingTimeIsRoundedUpToMinutes() {
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 0), "不到 1 分钟")
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 59), "不到 1 分钟")
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 60), "约 1 分钟")
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 725), "约 13 分钟", "按分钟向上取整")
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 3600), "约 1 小时")
    XCTAssertEqual(EpisodeTrialDownloadETA.text(seconds: 3723), "约 1 小时 3 分钟")
  }

  func testResourceProgressReaches100PercentOnlyWhenDownloaderReports100() {
    let downloading = entry(.notOnServer, trial: trial(.downloadingResource(progress: 99.6, remainingSeconds: 8)))
    XCTAssertEqual(downloading.panel.detail, "资源包已下载 99%，还需不到 1 分钟，下完还要整理和入库才能播放")
    XCTAssertEqual(downloading.accessibilityStatus, "试看中，资源包下载还需不到 1 分钟，99%")

    let complete = entry(.notOnServer, trial: trial(.downloadingResource(progress: 100)))
    XCTAssertEqual(complete.panel.detail, "资源包已下载 100%，下完还要整理和入库才能播放")
  }

  func testResourcePackWithoutReliablePercentSpinsAndStillSaysDownloading() {
    let indicator = EpisodeEntry.trialIndicator(trial(.downloadingResource(progress: nil, speed: "1.5M/s")))
    XCTAssertNil(indicator?.fraction, "整包百分比不能画成这一集的进度")
    XCTAssertEqual(indicator?.label, "下载中")
    XCTAssertEqual(indicator?.accessibilityLabel, "资源包下载中")

    let downloading = entry(.notOnServer, trial: trial(.downloadingResource(progress: nil, speed: "1.5M/s")))
    XCTAssertEqual(downloading.panel.detail, "资源包正在下载，下完还要整理和入库才能播放")
  }

  func testDownloadProgressIsClampedToTheRing() {
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.downloading(progress: 140)))?.fraction, 1)
    XCTAssertEqual(EpisodeEntry.trialIndicator(trial(.downloading(progress: -5)))?.fraction, 0)
    XCTAssertNil(EpisodeEntry.trialIndicator(trial(.downloading(progress: nil)))?.fraction, "拿不到进度时转圈")
  }

  func testTrialSubscriptionWithoutProgressYetCountsAsInProgress() {
    // App 刚启动，后台对账还没写进度，只有本机的试看订阅。
    let restored = entry(.notOnServer, trial: trial(subscriptionID: 81))
    XCTAssertEqual(
      restored.cardStatus, .trialInProgress(EpisodeEntry.TrialIndicator(label: "试看中", percentage: nil, stage: nil)))
    XCTAssertEqual(restored.panel.buttons, [.cancelTrial(subscriptionID: 81)])
  }

  func testAQueryFailureWhileOnlyFollowingTheDownloadKeepsShowingTheTrialInProgress() {
    // MoviePilot 提交下载后删了试看订阅，服务只在跟下载；这次没查成，照样显示试看中、不提供重新试看。
    let following = entry(
      .notOnServer, trial: trial(.unavailable("暂时无法确认试看进度"), followingDownload: true))
    XCTAssertEqual(
      following.cardStatus, .trialInProgress(EpisodeEntry.TrialIndicator(label: "试看中", percentage: nil, stage: nil)))
    XCTAssertFalse(following.canStartTrial)
    XCTAssertEqual(following.panel.detail, "暂时无法确认试看进度")
    XCTAssertEqual(following.panel.buttons, [], "订阅已经删了，没有可取消的")
  }

  func testATransientQueryFailureKeepsShowingTheTrialInProgress() {
    // 后台对账这次没查成（比如订阅刚被改过、稍后再核对），本机的试看订阅还在，照样显示试看中。
    let retrying = entry(
      .notOnServer, trial: trial(.unavailable("试看订阅的配置刚刚有变化，稍后再核对"), subscriptionID: 81))
    XCTAssertEqual(
      retrying.cardStatus, .trialInProgress(EpisodeEntry.TrialIndicator(label: "试看中", percentage: nil, stage: nil)))
    XCTAssertEqual(retrying.panel.detail, "试看订阅的配置刚刚有变化，稍后再核对")
    XCTAssertEqual(retrying.panel.buttons, [.cancelTrial(subscriptionID: 81)])
    XCTAssertFalse(retrying.canStartTrial)
  }

  func testEndedTrialWhoseSubscriptionIsStillBeingRemovedOffersNoCancel() {
    // 永久失败已经有了结局，删除订阅还没成功、后台接着收尾：不再提供取消。
    let cleaning = entry(.notOnServer, trial: trial(.concluded(.failed("集数对不上")), subscriptionID: 81))
    XCTAssertEqual(cleaning.cardStatus, .trialStopped(.failed("集数对不上")))
    XCTAssertFalse(cleaning.panel.buttons.contains(.cancelTrial(subscriptionID: 81)))
  }

  func testStartingKeepsTheTrialButtonInPlaceUntilTheResultArrives() {
    let starting = entry(.notOnServer, trial: trial(starting: true))
    XCTAssertEqual(starting.panel.buttons, [.startTrial(isRetry: false)], "按钮留在原位显示加载中")
    XCTAssertEqual(
      starting.cardStatus,
      .trialInProgress(EpisodeEntry.TrialIndicator(label: "正在发起试看", percentage: nil, stage: nil)))
    XCTAssertEqual(starting.notPlayableMessage, "正在发起试看，入库后才能播放")
  }

  func testCancellingIsShownAndCannotBeCancelledAgain() {
    let cancelling = entry(.notOnServer, trial: trial(.searching, subscriptionID: 81, cancelRequested: true))
    XCTAssertEqual(
      cancelling.cardStatus,
      .trialInProgress(EpisodeEntry.TrialIndicator(label: "正在取消试看", percentage: nil, stage: nil)))
    XCTAssertEqual(cancelling.notPlayableMessage, "正在取消试看")
    XCTAssertEqual(cancelling.panel.detail, EpisodeTrialHoldNotice.cancellingMessage)
    XCTAssertEqual(cancelling.panel.buttons, [])
  }

  func testNonAdminCannotCancel() {
    let watching = entry(.notOnServer, trial: trial(.searching, subscriptionID: 81), canCancel: false)
    XCTAssertEqual(watching.panel.buttons, [])
  }

  func testReadyTrialIsPlayableEvenBeforeAvailabilityIsRechecked() {
    let ready = entry(.notOnServer, trial: trial(.ready(server: "客厅")))
    XCTAssertEqual(ready.primaryAction, .play)
    XCTAssertEqual(ready.cardStatus, .playable)
    XCTAssertEqual(ready.panel.buttons, [.play])
  }

  // MARK: 只按季号集号找到的

  private let numberMatch = UncertainEpisodeMatch(season: 1, episode: 5, episodeGroup: nil, airDate: .matches)

  func testUnavailableLocalIndexAllowsRecheckWithoutPlayingOrDownloadingAnOldTrial() {
    for state in [MediaServerLibrary.IndexState.indexing, .offline] {
      let unavailable = EpisodeAvailability.localIndexUnavailable(state)
      XCTAssertTrue(unavailable.canRetryLibraryRead)
      for match in [nil, numberMatch] {
        let saved = trial(.ready(server: PlaybackServer.localName, uncertain: match))
        let current = entry(unavailable, trial: saved)
        XCTAssertFalse(current.offersPlayback)
        XCTAssertFalse(current.canStartTrial)
        XCTAssertTrue(current.panel.buttons.contains(.recheck))
        XCTAssertTrue(entry(.playable(server: PlaybackServer.localName), trial: saved).offersPlayback)
      }
      XCTAssertTrue(entry(unavailable, trial: trial(.ready(server: "客厅"))).isPlayable)
    }
    XCTAssertTrue(EpisodeAvailability.failed("读取失败").canRetryLibraryRead)
    XCTAssertFalse(EpisodeAvailability.notOnServer.canRetryLibraryRead)
  }

  func testDiscLookupFollowsVisibleEpisodesIncludingNumberMatches() {
    XCTAssertTrue(entry(.playable(server: "客厅")).canLocateDisc)
    XCTAssertTrue(entry(.uncertain(server: "客厅", match: numberMatch)).canLocateDisc)
    XCTAssertFalse(entry(.notOnServer).canLocateDisc)
    XCTAssertFalse(entry(nil, checking: true).canLocateDisc)
    var conflict = numberMatch
    conflict.identityConflict = true
    XCTAssertFalse(entry(.uncertain(server: "客厅", match: conflict)).canLocateDisc)
  }

  func testConflictingIDRequiresPanelEvenWithAnEarlierTrialResult() {
    var conflict = numberMatch
    conflict.identityConflict = true
    conflict.permitsNumberPlayback = true
    let availability = EpisodeAvailability.uncertain(server: "客厅", match: conflict)
    for snapshot in [trial(), trial(.ready(server: "客厅"))] {
      let item = entry(availability, trial: snapshot)
      XCTAssertTrue(item.offersPlayback)
      XCTAssertFalse(item.canStartTrial)
      XCTAssertEqual(item.cardStatus, .attention)
      XCTAssertEqual(item.accessibilityStatus, availability.message)
      XCTAssertTrue(item.accessibilityStatus?.contains("另一部剧") == true)
      XCTAssertNil(item.notPlayableMessage)
      XCTAssertEqual(item.primaryAction, .openPanel)
      XCTAssertEqual(item.playPauseAction, .openPanel)
      XCTAssertEqual(item.panel.buttons, [.recheck, .play])
      XCTAssertTrue(item.panel.proceedsDespiteWarning)
      XCTAssertEqual(item.panel.defaultButtonIndex, 0)
      XCTAssertEqual(item.panel.message, availability.message)
    }
  }

  func testNumberMatchShowsThePlayBadgeButExplainsBeforePlaying() {
    let uncertain = entry(.uncertain(server: "客厅", match: numberMatch))
    XCTAssertEqual(uncertain.cardStatus, .playable, "卡片上照样是播放角标")
    XCTAssertEqual(uncertain.primaryAction, .openPanel, "按下先看说明")
    XCTAssertEqual(uncertain.playPauseAction, .openPanel, "播放键也先看说明")
    XCTAssertFalse(uncertain.canStartTrial)
    XCTAssertNil(uncertain.notPlayableMessage)
    XCTAssertEqual(uncertain.accessibilityStatus, "可以播放，可能不是这一集")
    XCTAssertEqual(uncertain.panel.buttons, [.play])
    XCTAssertEqual(uncertain.panel.headline, "可能不是这一集", "先说结论")
    XCTAssertEqual(uncertain.panel.detail, "按第 1 季第 5 集找到，播出日期一致")
    XCTAssertEqual(uncertain.panel.tone, .caution)
    XCTAssertTrue(uncertain.panel.proceedsDespiteWarning, "按钮写「仍要播放」")
    XCTAssertEqual(
      entry(.uncertain(server: "客厅", match: numberMatch), block: .unsupported("试看需要管理员账号")).panel.message,
      numberMatch.message(server: "客厅"), "能不能试看都是同一段说明")
    let noMetadata = UncertainEpisodeMatch(
      season: 1, episode: 5, episodeGroup: nil, airDate: .unknown, serverHasNoMetadata: true)
    XCTAssertEqual(
      entry(.uncertain(server: "客厅", match: noMetadata)).panel.buttons, [.play, .recheck],
      "让刷新元数据的，刷新后要能在面板里重新检查")
    XCTAssertEqual(entry(.playable(server: "客厅")).playPauseAction, .play)
    XCTAssertEqual(entry(.notOnServer).playPauseAction, .explain(EpisodeAvailability.notOnServerMessage))
  }

  func testTrialThatLandsAsANumberMatchSaysItMayNotBeThisEpisode() {
    let ready = entry(.notOnServer, trial: trial(.ready(server: "客厅", uncertain: numberMatch)))
    XCTAssertFalse(ready.isPlayable)
    XCTAssertEqual(ready.primaryAction, .openPanel)
    XCTAssertEqual(ready.cardStatus, .playable)
    XCTAssertEqual(ready.panel.buttons, [.play])
    XCTAssertEqual(ready.panel.headline, "可能不是这一集")
    XCTAssertEqual(ready.panel.detail, "试看的这一集已经入库。按第 1 季第 5 集找到，播出日期一致")
  }

  // MARK: 试看结局

  func testEndingsAreShownInTheMiddleOfTheCardExceptTheUsersOwnCancel() {
    let noResource = entry(.notOnServer, trial: trial(.concluded(.noEligibleResource)))
    XCTAssertEqual(noResource.cardStatus, .trialStopped(.noEligibleResource))
    XCTAssertEqual(noResource.panel.buttons, [.startTrial(isRetry: true)])
    XCTAssertEqual(noResource.panel.detail, EpisodeTrialEnding.noEligibleResource.message)

    let organize = entry(.notOnServer, trial: trial(.concluded(.organizationFailed)))
    XCTAssertEqual(organize.panel.detail, EpisodeTrialEnding.organizationFailed.message)

    let cancelled = entry(.notOnServer, trial: trial(.concluded(.cancelled)))
    XCTAssertNil(cancelled.cardStatus, "用户自己取消是预期的结果，卡片上不提示")
    XCTAssertEqual(cancelled.panel.detail, "已取消试看，可以重新试看")
    XCTAssertEqual(cancelled.panel.buttons, [.startTrial(isRetry: true)])
  }

  func testEachEndingHasItsOwnShortLabel() {
    let labels: [(EpisodeTrialEnding, String?)] = [
      (.cancelled, nil), (.noEligibleResource, "没找到资源"), (.searchIncomplete("跳过"), "搜索失败"),
      (.organizationFailed, "整理失败"), (.lostTrack("找不到"), "无法跟踪"), (.removedElsewhere, "订阅已删"),
      (.modifiedElsewhere, "订阅已改"), (.failed("集数对不上"), "试看失败"),
    ]
    for (ending, label) in labels {
      XCTAssertEqual(ending.shortLabel, label, "\(ending)")
      XCTAssertEqual(EpisodeTrialEnding(.concluded(ending)), ending)
    }
    XCTAssertTrue(EpisodeTrialEnding.removedElsewhere.isHandledElsewhere)
    XCTAssertFalse(EpisodeTrialEnding.noEligibleResource.isHandledElsewhere)
    XCTAssertNil(EpisodeTrialEnding(.unavailable("暂时无法确认试看进度")), "不是结局的不保存")
  }

  // MARK: 同一季

  func testAnotherEpisodeOnTrialInTheSameSeasonBlocksThisOne() {
    let blocked = entry(.notOnServer, trial: trial(otherEpisode: 3))
    XCTAssertFalse(blocked.canStartTrial)
    XCTAssertEqual(blocked.panel.detail, "这一季的第 3 集正在试看，结束后才能试看这一集")
    XCTAssertEqual(blocked.panel.buttons, [.trialUnavailable(isRetry: false)])

    let subscribed = entry(.notOnServer, trial: trial(.waitingForSubscription))
    XCTAssertFalse(subscribed.canStartTrial)
    XCTAssertEqual(subscribed.panel.headline, "这一季已经有订阅")
    XCTAssertEqual(subscribed.panel.detail, "不能再单独试看这一集", "正式订阅不一定包含这一集，不承诺会下载")
    let paused = entry(.notOnServer, trial: trial(.subscriptionPaused))
    XCTAssertEqual(paused.panel.detail, "订阅已暂停，不能单独试看这一集")
  }

  func testConcludedTrialDoesNotHideTheCurrentHistoryCheckOrRetry() {
    let ended = trial(.concluded(.noEligibleResource))
    let checking = entry(.cached(server: "emby", checking: true), trial: ended)
    XCTAssertEqual(checking.panel.headline, "正在核对这一集")
    XCTAssertEqual(checking.panel.buttons, [.play])
    XCTAssertEqual(checking.primaryAction, .play)
    let failed = entry(.cached(server: "emby", checking: false), trial: ended)
    XCTAssertEqual(failed.panel.headline, "暂时无法确认这一集")
    XCTAssertEqual(failed.panel.buttons, [.recheck])
    XCTAssertEqual(failed.primaryAction, .openPanel)
    XCTAssertFalse(failed.canStartTrial)
  }

  func testConcludedTrialExplainsWhyRetryIsUnavailableWhileCheckingOrAfterReadFailure() {
    let ending = trial(.concluded(.noEligibleResource))
    let loading = entry(nil, trial: ending, checking: true).panel
    XCTAssertEqual(loading.headline, "试看结束")
    XCTAssertEqual(loading.buttons, [.trialUnavailable(isRetry: true)])
    XCTAssertEqual(loading.trialNote, "正在检查服务器上有没有这一集，查完才能试看")

    let verifying = entry(.checking(server: "客厅", files: 3), trial: ending).panel
    XCTAssertEqual(verifying.buttons, [.trialUnavailable(isRetry: true)])
    XCTAssertEqual(verifying.trialNote, "正在核对服务器上的文件，核对完才能试看")

    let failed = entry(.failed("连不上“客厅”"), trial: ending).panel
    XCTAssertEqual(failed.headline, "试看结束")
    XCTAssertEqual(failed.buttons, [.recheck, .trialUnavailable(isRetry: true)], "读取失败时能重新检查")
    XCTAssertEqual(failed.defaultButtonIndex, 0)
    XCTAssertEqual(failed.trialNote, "确认服务器上没有这一集后才能试看")

    let unidentified = entry(.unidentifiable(.missingEpisodeID), trial: ending).panel
    XCTAssertEqual(unidentified.buttons, [.trialUnavailable(isRetry: true)])
  }

  func testStartFeedbackOnlyCoversResultsTheCardCannotShow() {
    XCTAssertEqual(EpisodeEntry.startFeedback(.unavailable("MoviePilot 拒绝创建试看订阅")), "MoviePilot 拒绝创建试看订阅")
    XCTAssertEqual(EpisodeEntry.startFeedback(.subscriptionPaused), "这一季的订阅已暂停，不能单独试看这一集")
    XCTAssertNil(EpisodeEntry.startFeedback(.searching))
    XCTAssertNil(EpisodeEntry.startFeedback(.concluded(.noEligibleResource)))
  }

  // MARK: 试看服务里的状态

  func testSnapshotReadsProgressThenStoredEndingAndTheSeasonsOtherTrial() {
    let target = EpisodeTrialTarget(
      identity: MediaIdentity(source: "themoviedb", mediaId: "91"), tmdbID: 91, season: 2, episodeGroup: nil,
      seasonKey: "91|2|", episodeKey: "91|2||233|3", episodeNumber: 3, title: "试看测试")
    let credential = EpisodeTrialCredential(marker: "m", target: target, owner: "admin", subscriptionID: 81)
    let ending = EpisodeTrialStoredEnding(key: "91|2||235|5", ending: .noEligibleResource, endedAt: Date())

    let own = EpisodeTrialSnapshot(
      key: "91|2||233|3", seasonKey: "91|2|", progress: [:], endings: [ending], credentials: [credential])
    XCTAssertEqual(own.subscriptionID, 81)
    XCTAssertNil(own.otherEpisodeInSeason)
    XCTAssertTrue(own.isInProgress)

    let other = EpisodeTrialSnapshot(
      key: "91|2||235|5", seasonKey: "91|2|", progress: [:], endings: [ending], credentials: [credential])
    XCTAssertEqual(other.progress, .concluded(.noEligibleResource), "没有进度时用保存的结局")
    XCTAssertEqual(other.otherEpisodeInSeason, 3)
    XCTAssertNil(other.subscriptionID)

    // 第 3 集创建没确认：服务不为它轮询，换第 5 集试看时沿用它的标记，不挡第 5 集。
    let unconfirmed = EpisodeTrialCredential(marker: "m", target: target, owner: "admin")
    let notBlocked = EpisodeTrialSnapshot(
      key: "91|2||235|5", seasonKey: "91|2|", progress: [:], endings: [], credentials: [unconfirmed])
    XCTAssertNil(notBlocked.otherEpisodeInSeason)

    let refreshed = EpisodeTrialSnapshot(
      key: "91|2||235|5", seasonKey: "91|2|", progress: ["91|2||235|5": .searching], endings: [ending],
      credentials: [])
    XCTAssertEqual(refreshed.progress, .searching, "本次运行查到的进度优先")
  }

  func testTrialKeyForCardsMatchesTheRequestKey() throws {
    let media = MediaInfo(tmdb_id: 91, source: "themoviedb", media_id: "91", title: "试看测试", type: "电视剧")
    let episode = MoviePilotEpisode(TmdbEpisode(id: 233, episodeNumber: 3), season: 2, index: 2)
    let request = try XCTUnwrap(EpisodeTrialRequest(media: media, episode: episode, episodeGroup: "g1"))
    XCTAssertEqual(EpisodeTrialRequest.key(tmdbID: 91, episode: episode, episodeGroup: "g1"), request.key)
    XCTAssertEqual(EpisodeTrialRequest.key(tmdbID: 91, episode: episode, episodeGroup: " "), "91|2||233|3")
    XCTAssertNil(
      EpisodeTrialRequest.key(
        tmdbID: 91, episode: MoviePilotEpisode(TmdbEpisode(id: nil, episodeNumber: 3), season: 2, index: 2),
        episodeGroup: nil),
      "缺 TMDB 单集 ID 时不能试看")
  }

  // MARK: 播出日期

  func testUnairedEpisodesAreDetectedByDate() {
    XCTAssertEqual(EpisodeEntry.notAiredDate("2026-11-13", today: "2026-11-12"), "2026-11-13")
    XCTAssertNil(EpisodeEntry.notAiredDate("2026-11-12", today: "2026-11-12"), "当天播出的照常试看")
    XCTAssertNil(EpisodeEntry.notAiredDate("2026-11-01", today: "2026-11-12"))
    XCTAssertNil(EpisodeEntry.notAiredDate(nil, today: "2026-11-12"), "没有日期按已播出")
    XCTAssertNil(EpisodeEntry.notAiredDate("2026-1-3", today: "2026-11-12"), "认不出的格式按已播出")
    XCTAssertNil(EpisodeEntry.notAiredDate("明天", today: "2026-11-12"))
  }

  func testTodayIsInTheGivenTimeZone() {
    let instant = Date(timeIntervalSince1970: 1_794_441_600)  // 2026-11-12 00:00 UTC
    XCTAssertEqual(EpisodeEntry.todayString(now: instant, timeZone: TimeZone(identifier: "UTC")!), "2026-11-12")
    XCTAssertEqual(
      EpisodeEntry.todayString(now: instant, timeZone: TimeZone(identifier: "America/Los_Angeles")!), "2026-11-11")
  }
}
