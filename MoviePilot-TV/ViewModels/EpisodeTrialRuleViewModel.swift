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
  /// 自动配置默认过滤规则失败时的说明；只提示一次，之后静默沿用默认规则。
  @Published var provisioningMessage: String?

  private let service: EpisodeTrialService
  private let apiService: APIService

  init(service: EpisodeTrialService, apiService: APIService) {
    var draft = Subscribe(id: nil, name: "试看规则", type: "电视剧")
    service.rule.apply(to: &draft)
    self.draft = draft
    self.service = service
    self.apiService = apiService
  }

  /// 读取站点、下载器、目录和规则组作为可选值。失败时已保存的值照样保留，可以重试。
  /// 同时补齐默认过滤规则：失败只提示一次，之后沿用 MoviePilot 默认规则。
  func load() async {
    guard !isLoading else { return }
    isLoading = true
    defer { isLoading = false }
    loadErrorMessage = nil
    let session = apiService.sessionSnapshot()
    do {
      async let sites = apiService.fetchSites()
      async let downloaders = apiService.fetchDownloadClients()
      async let directories = apiService.fetchDirectories()
      async let filterGroups = apiService.fetchFilterRuleGroups()
      let loaded = try await (sites, downloaders, directories, filterGroups)
      guard apiService.isSessionUnchanged(from: session) else { return }
      options = SubscribeRuleOptions(
        sites: loaded.0.filter { $0.is_active?.value == true }, downloaders: loaded.1,
        savePaths: SubscribeRuleChoices.savePaths(from: loaded.2), filterGroups: loaded.3)
      // 默认组只在真正试看时创建；这里补进候选，避免它被当成失效选择或被误清。
      if !options.filterGroups.contains(where: { $0.name == EpisodeTrialFilterProvisioning.groupName }) {
        options.filterGroups.append(FilterRuleGroup(name: EpisodeTrialFilterProvisioning.groupName))
      }
    } catch is CancellationError {
      return
    } catch {
      guard apiService.isSessionUnchanged(from: session) else { return }
      Logger.error("加载试看规则选项失败: \(error)")
      loadErrorMessage = "试看订阅规则的选项没有加载完整，请重试。"
    }
    isLoading = false
    presentProvisioningFailureIfNeeded()
  }

  /// 返回是否已保存。服务随账号拆除后不会写入，避免存到另一个账号下。
  func save() -> Bool {
    saveErrorMessage = nil
    do {
      try service.saveRule(EpisodeTrialRule(settingsOf: draft))
      return true
    } catch {
      saveErrorMessage = "试看订阅规则没有保存，请关闭后重新打开。"
      return false
    }
  }

  /// 规则组由试看流程按需创建；这里只把最近一次失败提示一次，打开设置页本身不写服务器。
  private func presentProvisioningFailureIfNeeded() {
    guard let message = service.filterProvisioningFailure else { return }
    let key = Self.provisioningNoticeKey(apiService: apiService)
    guard !UserDefaults.standard.bool(forKey: key) else { return }
    UserDefaults.standard.set(true, forKey: key)
    provisioningMessage = message
  }

  /// 提示标记按服务器和账号分开，换账号后重新提示一次。
  private static func provisioningNoticeKey(apiService: APIService) -> String {
    "episodeTrialFilterProvisioningNotified.\(apiService.profileKey ?? "anonymous")"
  }
}
