import Combine
import Foundation

/// 设置页「试看订阅规则」的编辑草稿。打开时从当前账号保存的规则生成，按「保存」才写回；按 Menu 关掉不保存。
@MainActor
final class EpisodeTrialRuleViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 试看规则只保留会影响选种或下载的项。质量、分辨率、特效、关键词、自定义识别词会在规则组之前
  /// 硬过滤候选，和默认的「按做种人数与文件大小挑最快资源」冲突，不再提供。
  static let fields: [SubscribeSettingField] = [
    .sites, .downloader, .savePath, .searchImdb, .include, .exclude, .filterGroups,
  ]
  /// 质量、分辨率、特效不指定时沿用 MoviePilot 默认订阅配置，和站点、下载器等行一样叫「默认」。
  static let unspecifiedChoiceTitle = "默认"

  /// 借用订阅模型承载表单，设置行和订阅大面板共用；只用到规则类字段。
  @Published var draft: Subscribe
  @Published private(set) var options = SubscribeRuleOptions()
  @Published private(set) var isLoading = false
  @Published private(set) var loadErrorMessage: String?
  @Published private(set) var saveErrorMessage: String?
  /// 服务器上的试看规则组状态；没加载出来时为 nil。
  @Published private(set) var trialGroupStatus: TrialGroupStatus?
  @Published private(set) var isAddingTrialGroup = false
  /// 手动添加没成功时的说明；成功或还没按过时为 nil。
  @Published private(set) var addTrialGroupError: String?

  enum TrialGroupStatus: Equatable {
    case present
    /// 服务器上没有；`wasDeleted` 表示这台设备见过它、后来被删了。
    case missing(wasDeleted: Bool)
  }

  private let service: EpisodeTrialService
  private let apiService: APIService
  /// 打开草稿时试看分区是否已就绪；未打开前生成的默认草稿不得在后续原地核实后覆盖原规则。
  private let loadedFromOpenPartition: Bool

  init(service: EpisodeTrialService, apiService: APIService) {
    var draft = Subscribe(id: nil, name: "试看规则", type: "电视剧")
    service.rule.apply(to: &draft)
    self.draft = draft
    self.service = service
    self.apiService = apiService
    self.loadedFromOpenPartition = service.isPartitionOpen
  }

  /// 读取站点、下载器、目录和规则组作为可选值。失败时已保存的值照样保留，可以重试。打开设置页本身不写服务器。
  func load() async {
    guard !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    loadErrorMessage = nil
    let session = apiService.sessionSnapshot()
    do {
      async let sites = apiService.fetchSitesOptions()
      async let downloaders = apiService.fetchDownloadClientsOptions()
      async let directories = apiService.fetchDownloadDirectoriesOptions()
      async let filterGroups = apiService.fetchFilterRuleGroupsOptions(forceRefresh: true)
      let loaded = try await (sites, downloaders, directories, filterGroups)
      guard apiService.isSessionUnchanged(from: session) else { return }
      options = SubscribeRuleOptions(
        sites: loaded.0.filter { $0.is_active?.value == true }, downloaders: loaded.1,
        savePaths: DownloadDirectory.choices(loaded.2, for: .subscription), filterGroups: loaded.3)
      let hasTrialGroup = loaded.3.contains { $0.name == EpisodeTrialFilterProvisioning.groupName }
      if hasTrialGroup { service.noteFilterGroupPresent() }
      trialGroupStatus = hasTrialGroup ? .present : .missing(wasDeleted: service.hasSeenFilterGroup)
      // 服务器上没有时也补进候选，避免已保存的选择被当成失效而清掉；之后添加回来就能直接用。
      if !hasTrialGroup {
        options.filterGroups.append(FilterRuleGroup(name: EpisodeTrialFilterProvisioning.groupName))
      }
    } catch is CancellationError {
      return
    } catch {
      guard apiService.isSessionUnchanged(from: session) else { return }
      Logger.error("加载试看规则选项失败: \(error)")
      loadErrorMessage = APIError.readFailureText(error, fallback: "试看订阅规则的选项没有加载完整，请重试。")
    }
  }

  /// 「添加试看规则组」：在 MoviePilot 上补建试看规则组和它用到的规则。
  func addTrialGroup() async {
    guard !isAddingTrialGroup else { return }
    isAddingTrialGroup = true
    defer { isAddingTrialGroup = false }
    addTrialGroupError = nil
    switch await service.addFilterRulesFromSettings() {
    case .ready:
      trialGroupStatus = .present
    case .skipped:
      // 设置页只在试看可用时显示，这里没写就是会话变了或被取消，再按一次就行。
      addTrialGroupError = EpisodeTrialFilterProvisioning.Notice.addInterrupted
    case .failed(let reason):
      Logger.warning("[试看] 手动添加试看规则组没有成功：\(reason)")
      addTrialGroupError = EpisodeTrialFilterProvisioning.Notice.addFailed(reason)
    }
  }

  /// 草稿选用了试看组。
  var selectsTrialGroup: Bool {
    draft.filter_groups?.contains(EpisodeTrialFilterProvisioning.groupName) == true
  }

  /// 草稿除了试看组还选了别的组。
  var selectsOtherGroups: Bool {
    draft.filter_groups?.contains { $0 != EpisodeTrialFilterProvisioning.groupName } == true
  }

  /// 返回是否已保存。未加载原规则或服务随账号拆除后不会写入，避免默认草稿覆盖原规则或存到另一个账号下。
  func save() -> Bool {
    saveErrorMessage = nil
    guard loadedFromOpenPartition else {
      saveErrorMessage = "试看订阅规则没有保存，请关闭后重新打开。"
      return false
    }
    do {
      try service.saveRule(EpisodeTrialRule(settingsOf: draft))
      return true
    } catch {
      saveErrorMessage = "试看订阅规则没有保存，请关闭后重新打开。"
      return false
    }
  }
}
