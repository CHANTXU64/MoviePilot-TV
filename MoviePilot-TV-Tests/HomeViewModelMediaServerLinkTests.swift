import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class HomeViewModelMediaServerLinkTests: XCTestCase {
  /// HomeViewModel 的 nonisolated deinit 不能再因存储 @MainActor 类属性触发 tvOS 18 的隔离析构崩溃。
  func testTemporaryHomeViewModelsDeallocate() {
    for _ in 0..<20 {
      _ = HomeViewModel(apiService: APIService.isolatedTestingInstance())
    }
  }

  func testLatestBatchKeepsItemsWithMissingOrNullTitles() throws {
    let data = Data(
      """
      [
        {"id":"normal", "title":"正常标题"},
        {"id":"null", "title":null},
        {"id":"missing"}
      ]
      """.utf8
    )

    let items = try JSONDecoder().decode([MediaServerPlayItem].self, from: data)

    XCTAssertEqual(items.map(\.title), ["正常标题", "", ""])
  }

  func testLatestItemIdentityUsesStableServerScopedFields() throws {
    let items = try JSONDecoder().decode(
      [MediaServerPlayItem].self,
      from: Data(
        """
        [
          {"id":"item-1","title":"Emby","link":"https://emby/item-1?token=old","server_type":"emby"},
          {"id":"item-1","title":"Emby","link":"https://emby/item-1?token=new","server_type":"emby"},
          {"id":"item-1","title":"Plex","server_type":"plex"},
          {"item_id":"item-1","server_id":"server-1","title":"Emby","server_type":"emby"},
          {"item_id":"item-1","server_id":"server-1","title":"Emby","server_type":"emby"},
          {"item_id":"item-2","server_id":"server-1","title":"Emby 2","server_type":"emby"},
          {"item_id":"item-1","server_id":"server-2","title":"Other server","server_type":"emby"},
          {"id":"server-1-item-1","title":"Raw collision case","server_type":"emby"}
        ]
        """.utf8
      )
    )

    XCTAssertEqual(items[0].id, "playitem-4:emby-raw-6:item-1")
    XCTAssertEqual(items[1].id, items[0].id)
    XCTAssertNotEqual(items[2].id, items[0].id)
    XCTAssertEqual(items[3].id, "playitem-4:emby-pair-8:server-1-6:item-1")
    XCTAssertEqual(items[4].id, items[3].id)
    XCTAssertNotEqual(items[5].id, items[3].id)
    XCTAssertNotEqual(items[6].id, items[3].id)
    XCTAssertNotEqual(items[7].id, items[3].id)
  }

  func testEmbyDeepLinkUsesStructuredIdsWhenLinkIsInvalid() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "legacy-id",
        "item_id": "emby-item-1",
        "server_id": "emby-server-1",
        "title": "Emby Item",
        "link": "none",
        "server_type": "emby"
      }
      """)

    let openedURL = openMediaItemURL(item)
    let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(openedURL), resolvingAgainstBaseURL: false))
    let queryItems = queryItemMap(from: components)

    XCTAssertEqual(components.scheme, "emby")
    XCTAssertEqual(components.host, "items")
    XCTAssertEqual(queryItems["serverId"], "emby-server-1")
    XCTAssertEqual(queryItems["itemId"], "emby-item-1")
  }

  func testEmbyDeepLinkFallsBackToLinkFragmentWhenStructuredIdsAreMissing() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "legacy-id",
        "title": "Emby Item",
        "link": "https://emby.local/web/index.html#!/item?id=emby-item-2&context=home&serverId=emby-server-2",
        "server_type": "emby"
      }
      """)

    let openedURL = openMediaItemURL(item)
    let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(openedURL), resolvingAgainstBaseURL: false))
    let queryItems = queryItemMap(from: components)

    XCTAssertEqual(components.scheme, "emby")
    XCTAssertEqual(components.host, "items")
    XCTAssertEqual(queryItems["serverId"], "emby-server-2")
    XCTAssertEqual(queryItems["itemId"], "emby-item-2")
  }

  func testPlexInvalidLinkReportsFailureWithoutFallback() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "plex-raw-1",
        "title": "Plex Item",
        "link": "none",
        "server_type": "plex"
      }
      """)

    XCTAssertEqual(openMediaItemFailure(item), "无法打开媒体库：链接无效")
  }

  func testOpenMediaItemReportsInvalidLinkForUnknownServerType() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "unknown-1",
        "title": "Unknown Item",
        "link": "none",
        "server_type": "future-type"
      }
      """)

    XCTAssertEqual(openMediaItemFailure(item), "无法打开媒体库：链接无效")
  }

  func testOpenMediaItemReportsKnownUnsupportedServerType() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "jellyfin-1",
        "title": "Jellyfin Item",
        "link": "https://jellyfin.local/web/index.html#!/item?id=1",
        "server_type": "jellyfin"
      }
      """)

    XCTAssertEqual(openMediaItemFailure(item), "Jellyfin 暂不支持在 tvOS 打开媒体")
  }

  func testOpenMediaItemReportsUnknownServerType() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "future-1",
        "title": "Future Item",
        "link": "https://future.local/item",
        "server_type": "future-type"
      }
      """)

    XCTAssertEqual(
      openMediaItemFailure(item),
      "未知的媒体服务器类型（future-type）暂不支持在 tvOS 打开媒体")
  }

  func testEmbyValidLinkWithoutIdentifiersReportsGeneratedLinkFailure() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "emby-no-ids",
        "title": "Emby Item",
        "link": "https://emby.local/web/index.html",
        "server_type": "emby"
      }
      """)

    XCTAssertEqual(
      openMediaItemFailure(item),
      "未能生成 emby 的有效媒体库链接")
  }

  func testNilServerTypeWithValidLinkReportsUnsupported() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "no-type",
        "title": "No Type Item",
        "link": "https://media.local/item"
      }
      """)

    XCTAssertEqual(
      openMediaItemFailure(item),
      "未知的媒体服务器类型暂不支持在 tvOS 打开媒体")
  }

  func testOpenMediaItemReportsRejectedOpenURL() throws {
    let item = try decodePlayItem(
      """
      {
        "id": "emby-rejected",
        "item_id": "emby-item-1",
        "server_id": "emby-server-1",
        "title": "Emby Item",
        "link": "https://emby.local/web/index.html#!/item?id=emby-item-1&serverId=emby-server-1",
        "server_type": "emby"
      }
      """)

    XCTAssertEqual(
      openMediaItemFailure(item, handlerResult: .discarded),
      "无法打开媒体库 App，请确认已安装后重试")
  }

  func testSupportsMediaLibraryDeepLinkKnownCapabilities() {
    XCTAssertTrue(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .emby))
    XCTAssertTrue(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .plex))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .local))
    XCTAssertTrue(HomeViewModel.supportsMediaLibraryDeepLink(serverType: nil))
    XCTAssertTrue(
      HomeViewModel.supportsMediaLibraryDeepLink(serverType: MediaServerType(rawValue: "future-type")))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .jellyfin))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .trimemedia))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .ugreen))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .zspace))
    XCTAssertFalse(HomeViewModel.supportsMediaLibraryDeepLink(serverType: .vyo))
    XCTAssertEqual(
      MediaLibraryAppLink.resolve(
        serverType: .vyo, link: "http://vyo.local/items/1", itemID: "1", serverID: nil, rawID: "1"),
      .failure("Vyo 暂不支持在 tvOS 打开媒体"))
  }

  func testRecentCardsNeverPlayDirectlyAndOnlyJumpWhenTheServerAppCanOpen() {
    // 能跳转、不能在应用内播放（含关掉了「应用内播放」）：跳到媒体服务器 App（卡片带跳转图标）。
    XCTAssertTrue(HomeViewModel.opensMediaServerApp(canOpenMediaLibrary: true, canPlayInApp: false))
    // 能在应用内播放：打开详情页。
    XCTAssertFalse(HomeViewModel.opensMediaServerApp(canOpenMediaLibrary: true, canPlayInApp: true))
    // 服务器不支持跳转（如 Jellyfin）：一律打开详情页。
    XCTAssertFalse(HomeViewModel.opensMediaServerApp(canOpenMediaLibrary: false, canPlayInApp: false))
    XCTAssertFalse(HomeViewModel.opensMediaServerApp(canOpenMediaLibrary: false, canPlayInApp: true))
  }

  /// 解析不出条目时 Plex 只能打开 App 首页：结果必须是 appOnly，不能混进条目深链。
  func testPlexLinkWithoutItemTargetIsAppOnly() {
    let outcome = MediaLibraryAppLink.resolve(
      serverType: .plex,
      link: "http://plex.local/web/index.html",
      itemID: "raw-1",
      serverID: "srv",
      rawID: "raw-1")
    guard case .appOnly(let url) = outcome else {
      return XCTFail("应返回 appOnly，实际为 \(outcome)")
    }
    XCTAssertEqual(url.absoluteString, "plex://")
  }

  /// 媒体库页按下卡片直接打开 App：解析不出条目时仍打开 Plex 首页（详情页的跳转按钮才不接受它）。
  func testOpenMediaItemStillOpensPlexHomeWhenNoItemTarget() throws {
    let item = try decodePlayItem(
      #"{"id":"raw-1","title":"Plex Item","link":"http://plex.local/web/index.html","server_type":"plex"}"#)
    XCTAssertEqual(openMediaItemURL(item)?.absoluteString, "plex://")
  }

  /// 能解析出条目时仍是条目深链，不能被当成 App 首页。
  func testPlexPreplayLinkIsItemLink() throws {
    let outcome = MediaLibraryAppLink.resolve(
      serverType: .plex,
      link: "http://plex.local/web/index.html#!/media/srv/com.plexapp.plugins.library",
      itemID: nil,
      serverID: nil,
      rawID: "raw-1")
    guard case .url(let url) = outcome else {
      return XCTFail("应返回条目深链，实际为 \(outcome)")
    }
    let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(components.scheme, "plex")
    XCTAssertEqual(components.host, "preplay")
  }

  func testDetailPlayLinkBuildsAppDeepLinkForSupportedServers() throws {
    // `/mediaserver/play` 不给服务器类型：v3.1 起回包没有 server_type，v3.0 有但填的是服务器配置名。类型由调用方从服务器配置给。
    func link(_ json: String) throws -> MediaServerPlayLink {
      try JSONDecoder().decode(MediaServerPlayLink.self, from: Data(json.utf8))
    }
    let emby = try link(
      #"{"url":"http://emby.local/web/index.html#!/item?id=e1&context=home&serverId=srv","item_id":"e1","server_id":"srv"}"#)
    XCTAssertEqual(emby.appURL(serverType: .emby)?.absoluteString, "emby://items?serverId=srv&itemId=e1")

    // Plex 播放页面地址是 #!/server/{机器编号}/details?key=…，key 可能是数字或完整路径。
    let plexNumeric = try link(
      #"{"url":"http://plex.local/web/index.html#!/server/abc/details?key=123&X-Plex-Token=t","item_id":"123","server_id":"abc"}"#)
    let plexPath = try link(
      #"{"url":"http://plex.local/web/index.html#!/server/abc/details?key=%2Flibrary%2Fmetadata%2F123&X-Plex-Token=t","item_id":"123"}"#)
    for plex in [plexNumeric, plexPath] {
      let url = try XCTUnwrap(plex.appURL(serverType: .plex))
      let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
      XCTAssertEqual(components.scheme, "plex")
      XCTAssertEqual(components.host, "preplay")
      XCTAssertEqual(queryItemMap(from: components)["metadataKey"], "/library/metadata/123")
      XCTAssertEqual(queryItemMap(from: components)["server"], "abc")
    }

    let jellyfin = try link(#"{"url":"http://jf.local/web/index.html#!/details?id=j1&serverId=srv","item_id":"j1"}"#)
    XCTAssertNil(jellyfin.appURL(serverType: .jellyfin), "tvOS 上打不开的服务器不显示跳转按钮")
  }

  func testLibraryServerTypeComesFromTheItemsServerConfig() {
    let servers = [
      MediaServerConf(name: "Emby", type: "emby", enabled: FlexibleBool(true)),
      MediaServerConf(name: "Plex", type: "plex", enabled: FlexibleBool(true)),
      MediaServerConf(name: "旧 Jellyfin", type: "jellyfin", enabled: FlexibleBool(false)),
    ]
    XCTAssertEqual(MediaLibraryAppLink.serverType(named: "Emby", in: servers), .emby)
    XCTAssertEqual(MediaLibraryAppLink.serverType(named: "Plex", in: servers), .plex)
    XCTAssertNil(MediaLibraryAppLink.serverType(named: "旧 Jellyfin", in: servers), "停用的服务器不算")
    XCTAssertNil(MediaLibraryAppLink.serverType(named: nil, in: servers), "没给名称、启用的服务器类型不同时不猜")
    XCTAssertEqual(MediaLibraryAppLink.serverType(named: nil, in: Array(servers.prefix(1))), .emby, "只有一种类型时确定")
  }

  /// 旧后端不返回 item.server 时，空白类型配置仍可能是条目归属；不能把它过滤后
  /// 猜成另一种类型，否则深链会去另一台服务器上找同号条目。
  func testUnknownServerWithWhitespaceTypeDoesNotAssumeAnotherServerType() {
    let servers = [
      MediaServerConf(name: "Plex", type: "plex", enabled: FlexibleBool(true)),
      MediaServerConf(name: "空白类型", type: "   ", enabled: FlexibleBool(true)),
    ]

    XCTAssertNil(MediaLibraryAppLink.serverType(named: nil, in: servers))
    XCTAssertEqual(MediaLibraryAppLink.serverType(named: "Plex", in: servers), .plex)
  }

  private func makeHome(admin: Bool = true, version: String = "v3.3.2") -> HomeViewModel {
    let api = APIService.isolatedTestingInstance()
    api.currentUserForTesting = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(admin),
      permissions: nil, user_id: 1, user_name: "home", avatar: nil)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
    return HomeViewModel(apiService: api)
  }

  func testNonAdminCanOpenAndForwardAnEmbyLinkFrom332() throws {
    let home = makeHome(admin: false)
    let item = try decodePlayItem(#"{"item_id":"42","server_id":"srv","server_type":"emby","title":"电影","type":"电影"}"#)
    let expected = URL(string: "emby://items?serverId=srv&itemId=42")
    XCTAssertTrue(home.canOpenMediaLibrary(item))
    XCTAssertEqual(home.libraryJumpSnapshot(for: item, server: "mp", confirmedByNavigation: true)?.appLink, expected)
    var opened: URL?
    home.openMediaItem(item, using: OpenURLAction { opened = $0; return .handled }) { _ in XCTFail() }
    XCTAssertEqual(opened, expected)
  }

  func testNonAdminCannotOpenOrForwardAnEmbyLinkBefore332() throws {
    let home = makeHome(admin: false, version: "v3.3.1")
    let item = try decodePlayItem(#"{"item_id":"42","server_id":"srv","server_type":"emby","title":"电影","type":"电影"}"#)
    XCTAssertFalse(home.canOpenMediaLibrary(item))
    XCTAssertFalse(home.opensMediaServerApp(item, server: "mp"))
    XCTAssertEqual(home.continueWatchingAction(for: item, server: "mp"), .detail)
    XCTAssertNil(home.libraryJumpSnapshot(for: item, server: "mp", confirmedByNavigation: true))
    home.openMediaItem(item, using: OpenURLAction { _ in
      XCTFail("不应打开媒体服务器 App")
      return .discarded
    }) { _ in XCTFail("失效菜单不应再触发跳转") }
  }

  private func openMediaItemURL(_ item: MediaServerPlayItem) -> URL? {
    var openedURL: URL?
    let action = OpenURLAction { url in
      openedURL = url
      return .handled
    }
    makeHome().openMediaItem(item, using: action) { _ in }
    return openedURL
  }

  private func openMediaItemFailure(
    _ item: MediaServerPlayItem,
    handlerResult: OpenURLAction.Result = .handled
  ) -> String? {
    var failureMessage: String?
    let completion = expectation(description: "openMediaItem 失败出口")
    let action = OpenURLAction { _ in handlerResult }
    makeHome().openMediaItem(item, using: action) { message in
      failureMessage = message
      completion.fulfill()
    }
    wait(for: [completion], timeout: 1)
    return failureMessage
  }

  private func decodePlayItem(_ json: String) throws -> MediaServerPlayItem {
    let data = try XCTUnwrap(json.data(using: .utf8))
    return try JSONDecoder().decode(MediaServerPlayItem.self, from: data)
  }

  private func queryItemMap(from components: URLComponents) -> [String: String] {
    Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
  }
}
