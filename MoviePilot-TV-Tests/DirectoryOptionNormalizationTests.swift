import XCTest

@testable import MoviePilot_TV

/// 目录选项的取值边界。
///
/// 添加下载直接提交 `/download/paths` 给回的 `save_path`（远程自带存储前缀，客户端不再自行拼
/// `storage:path`）；订阅与试看规则沿用同一行的 `download_path`。两处都要**先 trim、再丢空、
/// 最后去重**：保存路径下拉框内建「自动」选项的 value 是空串，`PickerOption.id` 又直接取
/// `value`，空白路径活下来就会和「自动」撞成同一个 ID。
///
/// 同时覆盖 `storage` 可选化加固：后端 schema 是 `Optional[str]`，`storage/directories`
/// 返回的目录投影仍可能缺这个键；保持非可选会让整个目录数组解码失败。
@MainActor
final class DirectoryOptionNormalizationTests: XCTestCase {

  // MARK: - Fixtures

  private func directory(
    name: String = "目录",
    storage: String? = "local",
    downloadPath: String? = nil,
    savePath: String? = nil
  ) -> DownloadDirectory {
    return DownloadDirectory(
      name: name,
      storage: storage,
      download_path: downloadPath,
      save_path: savePath,
      priority: nil,
      media_type: nil,
      media_category: nil
    )
  }

  private func addDownloadViewModel(
    _ directories: [DownloadDirectory]
  ) -> AddDownloadViewModel {
    let viewModel = AddDownloadViewModel(
      torrent: TorrentInfo(
        site: 1,
        site_name: "站点",
        site_order: nil,
        title: "测试资源",
        description: nil,
        enclosure: "https://example.com/test.torrent",
        page_url: nil,
        size: 1024,
        seeders: nil,
        peers: nil,
        pubdate: nil,
        uploadvolumefactor: 1,
        downloadvolumefactor: 1,
        pri_order: nil,
        labels: nil,
        volume_factor: nil
      ),
      apiService: APIService.isolatedTestingInstance()
    )
    viewModel.directories = directories
    return viewModel
  }

  private func subscribeViewModel(
    _ directories: [DownloadDirectory]
  ) -> SubscribeSheetViewModel {
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 1, name: "目录测试", type: "电影"),
      apiService: APIService.isolatedTestingInstance())
    viewModel.directories = directories
    return viewModel
  }

  // MARK: - 添加下载：空/空白路径不得与「自动」撞车

  func testEmptyAndBlankPathsAreDroppedEntirely() {
    let viewModel = addDownloadViewModel([
      directory(name: "空串", storage: "local", downloadPath: "", savePath: ""),
      directory(name: "纯空白", storage: "local", downloadPath: "   ", savePath: "   "),
      directory(
        name: "远程空白", storage: "u115", downloadPath: "   ", savePath: "u115:   "),
      directory(name: "缺键", storage: "qbittorrent", downloadPath: nil, savePath: nil),
      directory(
        name: "正常", storage: "local", downloadPath: "/downloads", savePath: "/downloads"),
    ])

    XCTAssertEqual(viewModel.directoryOptions.map(\.value), ["/downloads"])
    XCTAssertFalse(
      viewModel.directoryOptions.map(\.value).contains(""),
      "空串路径会与内建「自动」选项撞成同一个 ID")
    XCTAssertFalse(
      viewModel.directoryOptions.map(\.value).contains("u115:"),
      "远程空白路径不能退化成只有存储前缀的伪路径")
  }

  /// 下拉框实际渲染的是「自动」+ `directoryOptions`，此处按同样方式组合后断言身份唯一 ——
  /// 这就是审计要求的「保留唯一自动项」，不需要额外占位，靠列表里不再出现空串达成。
  func testComposedPickerOptionsKeepUniqueIdentities() {
    let viewModel = addDownloadViewModel([
      directory(storage: "local", downloadPath: "", savePath: ""),
      directory(storage: "qbittorrent", downloadPath: "  ", savePath: "  "),
      directory(storage: "local", downloadPath: "/downloads", savePath: "/downloads"),
    ])

    let options = [PickerOption(title: "自动", value: "")]
      + viewModel.directoryOptions

    XCTAssertEqual(options.map(\.title), ["自动", "目录（/downloads）"])
    XCTAssertEqual(Set(options.map(\.id)).count, options.count, "Picker ID 必须唯一")
  }

  func testPathsAreTrimmedBeforeDeduplication() {
    let viewModel = addDownloadViewModel([
      directory(
        name: "带空白", storage: "local", downloadPath: " /downloads ", savePath: " /downloads "),
      directory(
        name: "原样", storage: "local", downloadPath: "/downloads", savePath: "/downloads"),
    ])

    XCTAssertEqual(
      viewModel.directoryOptions.map(\.value), ["/downloads"],
      "先 trim 再去重，同一路径的带空白写法应合并为一项")
  }

  func testLocalAndRemotePathsWithSameSuffixStayDistinct() {
    let viewModel = addDownloadViewModel([
      directory(storage: "local", downloadPath: "/downloads", savePath: "/downloads"),
      directory(
        storage: "qbittorrent", downloadPath: "/downloads",
        savePath: "qbittorrent:/downloads"),
      directory(storage: "local", downloadPath: "/downloads", savePath: "/downloads"),
    ])

    XCTAssertEqual(viewModel.directoryOptions.map(\.value), ["/downloads", "qbittorrent:/downloads"])
  }

  func testDeclarationOrderIsPreserved() {
    let viewModel = addDownloadViewModel([
      directory(storage: "qbittorrent", downloadPath: "/remote", savePath: "qbittorrent:/remote"),
      directory(storage: "local", downloadPath: "/local", savePath: "/local"),
    ])

    XCTAssertEqual(viewModel.directoryOptions.map(\.value), ["qbittorrent:/remote", "/local"])
  }

  // MARK: - 订阅：同一套规范化

  func testSubscribeSavePathOptionsTrimBlankAndDeduplicate() {
    let viewModel = subscribeViewModel([
      directory(name: "空白", downloadPath: "   "),
      directory(name: "带空白", downloadPath: " /downloads "),
      directory(name: "重复", downloadPath: "/downloads"),
      directory(name: "空串", downloadPath: ""),
      directory(name: "媒体库", downloadPath: "/media"),
    ])

    XCTAssertEqual(viewModel.ruleOptions.savePaths.map(\.value), ["/downloads", "/media"])
  }

  func testSubscribeSavePathOptionsDropsNilPaths() {
    let viewModel = subscribeViewModel([
      directory(name: "无路径"),
      directory(name: "正常", downloadPath: "/downloads"),
    ])

    XCTAssertEqual(viewModel.ruleOptions.savePaths.map(\.value), ["/downloads"])
  }

  // MARK: - `storage` 可选化加固

  func testMissingStorageStillDecodesWholeDirectoryArray() throws {
    let json = Data(
      """
      [
        {"name":"缺 storage","download_path":"/downloads","transfer_type":"copy"},
        {"name":"正常","storage":"local","download_path":"/media","transfer_type":"copy"}
      ]
      """.utf8)

    let directories = try JSONDecoder().decode([TransferDirectoryConf].self, from: json)

    XCTAssertEqual(directories.count, 2, "一条缺 storage 不应拖垮整个数组")
    XCTAssertNil(directories[0].storage)
    XCTAssertEqual(directories[1].storage, "local")
  }

  func testNullStorageDecodesWithoutDroppingTheDirectory() throws {
    let json = Data(
      """
      [{"name":"null storage","storage":null,"download_path":"/downloads","transfer_type":"copy"}]
      """.utf8)

    let directories = try JSONDecoder().decode([TransferDirectoryConf].self, from: json)

    XCTAssertEqual(directories.count, 1, "storage 为 null 不能把目录整条丢掉")
    XCTAssertNil(directories.first?.storage)
  }

  /// `storage/directories` 的 name/transfer_type 都是后端 Optional 字段：稀疏条目只让这两个值
  /// 为 nil，不能把整批目录解挂（否则手动整理页会整体「加载失败」）。
  func testMissingNameAndTransferTypeStillDecodeWholeDirectoryArray() throws {
    let json = Data(
      """
      [
        {"library_path":"/media/movies"},
        {"name":null,"library_path":"/media/tv","transfer_type":null},
        {"name":"正常","library_path":"/media/music","transfer_type":"move"}
      ]
      """.utf8)

    let directories = try JSONDecoder().decode([TransferDirectoryConf].self, from: json)

    XCTAssertEqual(directories.count, 3, "缺 name/transfer_type 不应拖垮整个数组")
    XCTAssertNil(directories[0].name)
    XCTAssertNil(directories[0].transfer_type)
    XCTAssertNil(directories[1].name)
    XCTAssertNil(directories[1].transfer_type)
    XCTAssertEqual(directories[2].name, "正常")
    XCTAssertEqual(directories[2].transfer_type, "move")
  }
}
