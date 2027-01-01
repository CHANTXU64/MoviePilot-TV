import XCTest
import SwiftUI

@testable import MoviePilot_TV

@MainActor
final class APIServiceCompatibilityEndpointTests: XCTestCase {
  func testFetchSettingsReadsPublicBackendVersion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = nil

    let settings = try await service.fetchSettings()

    XCTAssertEqual(settings.BACKEND_VERSION, "v2.13.14")
    XCTAssertEqual(settings.FRONTEND_VERSION, "v2.13.15")
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/system/global" }, ["/api/v1/system/global"])
    let queries = await CompatibilityEndpointURLProtocol.stub.requestQueries()
    XCTAssertEqual(
      queries.compactMap { $0 }.filter { $0 == "token=moviepilot" },
      ["token=moviepilot"]
    )
  }

  func testLoginSendsFormURLEncodedBodyWithEscapedSpecialCharacters() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = nil

    do {
      _ = try await service.fixtureManager.login(
        username: "user+plus",
        password: "p%ss&C++ 密"
      )
      XCTFail("Expected stub token decoding to fail")
    } catch {
      // stub 默认响应无法解码为 Token，登录必然失败；重点是捕获实际请求体。
    }

    let capturedBody = await CompatibilityEndpointURLProtocol.stub.requestBody(
      suffix: "/login/access-token"
    )
    let body = try XCTUnwrap(capturedBody)
    let bodyString = try XCTUnwrap(String(data: body, encoding: .utf8))
    XCTAssertTrue(bodyString.contains("username=user%2Bplus"))
    XCTAssertTrue(bodyString.contains("password=p%25ss%26C%2B%2B%20%E5%AF%86"))
    XCTAssertFalse(bodyString.contains("user+plus"))
    XCTAssertFalse(bodyString.contains("C++"))
  }

  func testSearchMediaEncodesQueryValuesLikeWebAxios() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = nil

    _ = try await service.searchMedia(query: "C++ 电影", page: 1)

    let queries = await CompatibilityEndpointURLProtocol.stub.matchingQueries(
      suffix: "/media/search"
    )
    let query = try XCTUnwrap(queries.compactMap { $0 }.last)
    XCTAssertTrue(query.contains("title=C%2B%2B%20%E7%94%B5%E5%BD%B1"))
    XCTAssertFalse(query.contains("title=C++"))
  }

  func testFetchSettingsRejectsExplicitFailureBeforeDecodingWrappedData() async {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = nil

    for wrappedData in ["{}", "[]"] {
      await CompatibilityEndpointURLProtocol.stub.reset()
      await CompatibilityEndpointURLProtocol.stub.setPublicSettingsResponse(
        Data(
          """
          {"success":false,"message":"raw failure","message_i18n":"读取设置失败","data":\(wrappedData)}
          """.utf8
        )
      )

      do {
        _ = try await service.fetchSettings()
        XCTFail("Expected an explicit failure response for data: \(wrappedData)")
      } catch {
        guard case APIError.serverMessage(let message) = error else {
          XCTFail("Expected serverMessage, got \(error)")
          continue
        }
        XCTAssertEqual(message, "读取设置失败")
      }
    }
  }

  func testLiteUsesPublicEditionAcrossUserSettingsAndSameVersionChanges() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    let model = SystemViewModel(apiService: service)
    let standard = Data(#"{"success":true,"data":{"BACKEND_VERSION":"v3.4.0"}}"#.utf8)
    let lite = Data(#"{"success":true,"data":{"BACKEND_VERSION":"v3.4.0","APP_EDITION":"lite"}}"#.utf8)
    for (body, edition) in [(standard, MoviePilotEdition.standard), (lite, .lite), (standard, .standard)] {
      await stub.setPublicSettingsResponse(body)
      let settings = try await service.fetchSettings()
      XCTAssertEqual(service.backendEdition, edition)
      XCTAssertEqual(settings.isAiRedoEnabled, edition == .standard)
      XCTAssertEqual(settings.RECOGNIZE_SOURCE, "douban")
      XCTAssertEqual(model.backendVersionText, edition == .lite ? "Lite v3.4.0" : "v3.4.0")
      XCTAssertNil(model.backendVersionStatusLine)
    }
    await stub.setPublicSettingsResponse(lite)
    await stub.setUserSettingsFailure(statusCode: 403)
    let settings = try await service.fetchSettings()
    XCTAssertEqual(settings.edition, .lite)
    XCTAssertFalse(settings.isAiRedoEnabled)
    XCTAssertEqual(model.latestCompatibleMoviePilotVersion, "Lite v3.4.0")
  }

  func testFetchSettingsMergesLoggedInUserSettings() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"

    let settings = try await service.fetchSettings()

    XCTAssertEqual(settings.BACKEND_VERSION, "v2.13.14")
    XCTAssertEqual(settings.RECOGNIZE_SOURCE, "douban")
    XCTAssertEqual(settings.USER_UNIQUE_ID, "compat-user")
    XCTAssertEqual(settings.AI_AGENT_ENABLE?.value, true)
    XCTAssertEqual(settings.SUBSCRIBE_SHARE_MANAGE?.value, true)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    assertContainsSubsequence(
      ["/api/v1/system/global", "/api/v1/system/global/user"],
      in: paths
    )
  }

  func testFetchSettingsKeepsPublicSettingsWhenLoggedInUserSettingsFails() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setUserSettingsFailure(statusCode: 404)
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"

    let settings = try await service.fetchSettings()

    XCTAssertEqual(settings.BACKEND_VERSION, "v2.13.14")
    XCTAssertEqual(settings.FRONTEND_VERSION, "v2.13.15")
    XCTAssertNil(settings.AI_AGENT_ENABLE)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    assertContainsSubsequence(
      ["/api/v1/system/global", "/api/v1/system/global/user"],
      in: paths
    )
  }

  func testFetchSettingsKeepsSessionWhenUserSettingsForbiddenCannotProveTokenInvalid()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setUserSettingsFailure(statusCode: 403)
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "limited-user",
      avatar: nil
    )
    setCredential(account: "username", value: "limited-user")
    setCredential(account: "password", value: "stale-password")

    let settings = try await service.fetchSettings()

    XCTAssertEqual(settings.BACKEND_VERSION, "v2.13.14")
    XCTAssertEqual(service.token, "token")
    XCTAssertEqual(service.currentUser?.user_name, "limited-user")
    XCTAssertNil(service.fixtureManager.loginDraft)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    assertContainsSubsequence(
      ["/api/v1/system/global", "/api/v1/system/global/user", "/api/v1/user/current"],
      in: paths
    )
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testPublicSystemConfigReadersUsePublicSettingEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    service.currentUserForTesting = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["search": true],
      user_name: "search-user",
      avatar: nil
    )

    _ = try await service.fetchStorages()
    _ = try await service.fetchIndexerSites()
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    assertContainsSubsequence(
      [
        "/api/v1/system/setting/public/Storages",
        "/api/v1/system/setting/public/IndexerSites",
      ],
      in: paths
    )
  }

  func testDownloadAndLibraryDirectoriesUseStructuredEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")

    await CompatibilityEndpointURLProtocol.stub.setDownloadPathsResponse(
      #"{"success":true,"data":[{"name":"电影","storage":"local","download_path":"/downloads","save_path":"/downloads"}]}"#
        .data(using: .utf8))
    let downloadDirectories = try await service.fetchDownloadDirectories()
    XCTAssertEqual(downloadDirectories.map(\.name), ["电影"])
    XCTAssertEqual(downloadDirectories.first?.save_path, "/downloads")

    await CompatibilityEndpointURLProtocol.stub.setStorageDirectoriesResponse(
      #"{"success":true,"data":[{"name":"电影库","library_path":"/media/movies","library_storage":"local","transfer_type":"move"}]}"#
        .data(using: .utf8))
    let libraryDirectories = try await service.fetchLibraryDirectories()
    XCTAssertEqual(libraryDirectories.map(\.library_path), ["/media/movies"])

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/download/paths"))
    XCTAssertTrue(paths.contains("/api/v1/storage/directories"))
    let queries = await CompatibilityEndpointURLProtocol.stub.requestQueries()
    XCTAssertTrue(
      queries.compactMap { $0 }.contains { $0.contains("directory_type=library") },
      "整理目录必须限定 library 用途")
  }

  func testLibraryDirectoriesUseStructuredEndpointAtV3Boundary() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.0")

    await CompatibilityEndpointURLProtocol.stub.setStorageDirectoriesResponse(
      #"{"success":true,"data":[{"name":"电影库","library_path":"/media/movies","library_storage":"local","transfer_type":"move"}]}"#
        .data(using: .utf8))
    let directories = try await service.fetchLibraryDirectories()
    XCTAssertEqual(directories.map(\.library_path), ["/media/movies"])

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/storage/directories"))
    XCTAssertFalse(paths.contains("/api/v1/system/setting/public/Directories"))
  }

  func testLibraryDirectoriesFallBackWhenVersionMissingOrUnparseable() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"

    await CompatibilityEndpointURLProtocol.stub.setPublicDirectoriesResponse(
      #"{"success":true,"data":{"value":[{"name":"电影库","library_path":"/media/movies","library_storage":"local","transfer_type":"move"}]}}"#
        .data(using: .utf8))

    // 版本读不出：不走新接口。
    service.settingsForTesting = nil
    let missingVersion = try await service.fetchLibraryDirectories()
    XCTAssertEqual(missingVersion.map(\.library_path), ["/media/movies"])

    // 版本无法解析：同样不走新接口。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "not-a-version")
    let unparseableVersion = try await service.fetchLibraryDirectories()
    XCTAssertEqual(unparseableVersion.map(\.library_path), ["/media/movies"])

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/storage/directories"))
  }

  func testLibraryDirectoriesFallBackToPublicConfigBeforeV3() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    await CompatibilityEndpointURLProtocol.stub.setPublicDirectoriesResponse(
      #"{"success":true,"data":{"value":[{"name":"电影库","library_path":"/media/movies","library_storage":"local","transfer_type":"move"}]}}"#
        .data(using: .utf8))
    let directories = try await service.fetchLibraryDirectories()
    XCTAssertEqual(directories.map(\.library_path), ["/media/movies"])

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/system/setting/public/Directories"))
    XCTAssertFalse(paths.contains("/api/v1/storage/directories"))

    // v2 没配置过目录时 value 为 null，回退路径按空列表处理。
    await CompatibilityEndpointURLProtocol.stub.setPublicDirectoriesResponse(
      #"{"success":true,"data":{"value":null}}"#.data(using: .utf8))
    let nullValueDirectories = try await service.fetchLibraryDirectories()
    XCTAssertTrue(nullValueDirectories.isEmpty)

    // 缺 value 键或 data 为 null 说明回包不是公开目录配置，不能静默当成空目录。
    for response in [#"{"success":true,"data":{}}"#, #"{"success":true,"data":null}"#] {
      await CompatibilityEndpointURLProtocol.stub.setPublicDirectoriesResponse(
        response.data(using: .utf8))
      do {
        _ = try await service.fetchLibraryDirectories()
        XCTFail("回包 \(response) 应按解码失败处理")
      } catch {}
    }
  }

  func testSubscriptionActionsMatchBackendSuccessResponseContract() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setSubscriptionActionsFail(false)
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .subscribe)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let statusResult = try await service.updateSubscriptionStatus(id: 41, state: "S")
    let searchSucceeded = try await service.searchSubscription(id: 41)
    let resetResult = try await service.resetSubscription(id: 41)
    XCTAssertTrue(statusResult.success)
    XCTAssertNil(statusResult.message)
    XCTAssertTrue(searchSucceeded)
    XCTAssertTrue(resetResult.success)
    XCTAssertNil(resetResult.message)

    let methods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let queries = await CompatibilityEndpointURLProtocol.stub.requestQueries()
    let actionIndexes = paths.indices.filter { paths[$0].hasPrefix("/api/v1/subscribe/") }
    XCTAssertEqual(actionIndexes.map { methods[$0] }, ["PUT", "POST", "POST"])
    XCTAssertEqual(
      actionIndexes.map { paths[$0] },
      [
        "/api/v1/subscribe/status/41",
        "/api/v1/subscribe/search/41",
        "/api/v1/subscribe/reset/41",
      ]
    )
    XCTAssertEqual(actionIndexes.map { queries[$0] }, ["state=S", nil, nil])
  }

  func testSubscriptionActionsMatchBackendFailureResponseContract() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setSubscriptionActionsFail(true)
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .subscribe)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")

    let statusResult = try await service.updateSubscriptionStatus(id: 41, state: "S")
    let searchSucceeded = try await service.searchSubscription(id: 41)
    let resetResult = try await service.resetSubscription(id: 41)
    XCTAssertFalse(statusResult.success)
    XCTAssertEqual(statusResult.message, "订阅不存在")
    XCTAssertFalse(searchSucceeded)
    XCTAssertFalse(resetResult.success)
    XCTAssertEqual(resetResult.message, "订阅不存在")
  }

  func testMediaDetailLibraryEndpointMatchesWebContract() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    // 这个用例钉住 v3 的 `success` 语义；未解析版本的 v2 兜底另有用例。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from:
        #"{"tmdb_id":42,"title":"电影","year":"2026","type":"电影"}"#
        .data(using: .utf8)!
    )

    let exists = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertNotNil(exists)

    let capturedExistsQuery =
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/mediaserver/exists")
    let existsQuery = try XCTUnwrap(capturedExistsQuery)
    XCTAssertEqual(
      Set(existsQuery.split(separator: "&").map(String.init)),
      Set([
        "media_source=themoviedb",
        "media_id=42",
        "title=%E7%94%B5%E5%BD%B1",
        "year=2026",
        "mtype=%E7%94%B5%E5%BD%B1",
      ])
    )
  }

  func testSubscriptionLookupMatchesV304CrossSourceMetadataContract() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setSubscriptionLookupResponse(
      #"{"id":701,"media_source":"themoviedb","media_id":"42"}"#.data(using: .utf8)!)
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from:
        #"{"media_source":"douban","media_id":"34943510","title":"跨来源电影","year":"2026","type":"电影"}"#
        .data(using: .utf8)!
    )

    let lookup = try await service.fetchSubscriptionLookup(media: media)
    XCTAssertEqual(lookup?.id, 701)

    _ = try await service.fetchSubscriptionLookup(
      media: media,
      includeVideoMetadataFallback: false
    )

    let queries = await CompatibilityEndpointURLProtocol.stub.matchingQueries(
      suffix: "/subscribe/media/34943510")
    XCTAssertEqual(queries.count, 2)
    XCTAssertEqual(
      Self.queryValues(queries[0]),
      [
        "media_source": "douban",
        "title": "跨来源电影",
        "year": "2026",
        "mtype": "电影",
      ]
    )
    XCTAssertEqual(
      Self.queryValues(queries[1]),
      [
        "media_source": "douban",
        "title": "跨来源电影",
      ]
    )
  }

  func testMediaDetailLibraryEndpointTreatsEmptyItemAsNotInLibrary() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    // 这个用例钉住 v3 的 `success` 语义；未解析版本的 v2 兜底另有用例。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from:
        #"{"tmdb_id":42,"title":"电影","year":"2026","type":"电影"}"#
        .data(using: .utf8)!
    )

    // v3.0.1 起 `success` 恒为 true，未入库时只有 `data.item` 为空对象。
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":true,"data":{"item":{}}}"#.data(using: .utf8)!)
    let missing = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertNil(missing, "v3 的 success=true + 空 item 必须判为未入库")

    // 命中时 `data.item.id` 非空。
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":true,"data":{"item":{"id":"library/42"}}}"#.data(using: .utf8)!)
    let itemRef = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertEqual(itemRef, MediaServerItemRef(itemID: "library/42", server: nil), "播放入口需要原样拿到条目 ID")

    // v3.2.6 起同一条记录还带条目所属服务器的配置名称；空白名称按没有处理。
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":true,"data":{"item":{"id":"7","server":"家里的 Emby"}}}"#.data(using: .utf8)!)
    let withServer = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertEqual(withServer, MediaServerItemRef(itemID: "7", server: "家里的 Emby"))
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":true,"data":{"item":{"id":"7","server":"  "}}}"#.data(using: .utf8)!)
    let blankServer = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertEqual(blankServer, MediaServerItemRef(itemID: "7", server: nil))

    // 已解析的 v3 把 `success:false` 当失败 envelope，严格解包必须抛错；
    // 未解析版本对实际 v2 的兜底见 `testUnresolvedMediaServerExistsTreatsV2SuccessFalseAsMissing`。
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":false,"data":{"item":{}}}"#.data(using: .utf8)!)
    do {
      _ = try await service.fetchMediaServerItemRef(media: media)
      XCTFail("success:false 必须按失败 envelope 抛错")
    } catch let error as APIError {
      guard case .serverMessage = error else {
        return XCTFail("应当是后端 envelope 报错，实际 \(error)")
      }
    } catch {
      XCTFail("应当是 APIError，实际 \(error)")
    }
  }

  func testAniListDetailAuxiliaryEndpointsMatchWebContract() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let media = MediaInfo(
      anilist_id: 154_587,
      source: "anilist",
      title: "葬送的芙莉莲",
      type: "电视剧"
    )

    let actors = try await service.fetchMediaActors(detail: media, page: 1)
    let recommendations = try await service.fetchMediaRecommendations(detail: media, page: 1)

    XCTAssertEqual(actors.first?.source, "anilist")
    XCTAssertEqual(actors.first?.raw_id, "95097")
    XCTAssertEqual(
      recommendations.first?.identity,
      MediaIdentity(source: "anilist", mediaId: "20954")
    )
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      paths,
      [
        "/api/v1/anilist/credits/154587",
        "/api/v1/anilist/recommend/154587",
      ]
    )
  }

  func testManualMediaSearchMatchesWebSelectorContractAndKeepsAniListNativeID()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let items = try await service.searchManualMedia(
      title: "葬送的芙莉莲",
      source: .anilist
    )

    let item = try XCTUnwrap(items.first)
    XCTAssertEqual(item.source, "anilist")
    XCTAssertEqual(ManualMediaSelection.mediaId(for: item, source: .anilist), "154587")
    let query = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/media/search")
    )
    XCTAssertEqual(
      query,
      [
        "title": "葬送的芙莉莲",
        "page": "1",
        "count": "20",
        "media_source": "anilist",
      ]
    )
    XCTAssertNil(query["type"])
  }

  func testTMDBRecognitionPinsSearchAndFallbackToTMDBSource() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "搜索未命中",
      data: Data("[]".utf8)
    )
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let tmdbID = try await service.recognizeTmdbId(
      title: "搜索未命中",
      year: "2026",
      type: "电视剧"
    )

    XCTAssertEqual(tmdbID, 209_867)
    let searchQuery = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/media/search")
    )
    XCTAssertEqual(searchQuery["media_source"], "themoviedb")
    let recognizeQuery = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/media/recognize")
    )
    XCTAssertEqual(recognizeQuery["media_source"], "themoviedb")
    XCTAssertEqual(recognizeQuery["title"], "搜索未命中 2026")
  }

  func testManualMediaSearchOlderSuccessCannotRestoreResultsAfterEmptySearch() async {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let oldGate = CompatibilityEndpointAsyncGate()
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "旧搜索",
      data: Data(#"[{"tmdb_id":100,"title":"旧结果","type":"电影"}]"#.utf8),
      waitFor: oldGate
    )
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: service)
    viewModel.keyword = "旧搜索"
    let oldSearch = Task { @MainActor in await viewModel.search() }
    await oldGate.waitForWaiter()

    viewModel.keyword = "  "
    await viewModel.search()
    await oldGate.open()
    await oldSearch.value

    XCTAssertTrue(viewModel.items.isEmpty)
    XCTAssertFalse(viewModel.isLoading)
  }

  /// 搜索失败不能看起来像「没有结果」：失败、没结果、有结果分别给出不同状态；关闭后回到初始状态。
  func testManualMediaSearchReportsFailureAndNoResultsSeparately() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "失败搜索", statusCode: 500, data: Data(#"{"message":"failed"}"#.utf8), waitFor: nil)
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "没有的片", data: Data("[]".utf8), waitFor: nil)
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "有的片", data: Data(#"[{"tmdb_id":300,"title":"有的片","type":"电影"}]"#.utf8),
      waitFor: nil)
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: service)
    XCTAssertEqual(viewModel.outcome, .idle)

    viewModel.keyword = "失败搜索"
    await viewModel.search()
    XCTAssertEqual(viewModel.outcome, .failed)
    XCTAssertTrue(viewModel.items.isEmpty)

    viewModel.keyword = " 没有的片 "
    await viewModel.search()
    XCTAssertEqual(viewModel.outcome, .noResults(keyword: "没有的片"))

    viewModel.keyword = "有的片"
    await viewModel.search()
    XCTAssertEqual(viewModel.outcome, .idle)
    XCTAssertEqual(viewModel.items.map(\.title), ["有的片"])

    viewModel.keyword = "失败搜索"
    await viewModel.search()
    XCTAssertEqual(viewModel.outcome, .failed)
    viewModel.presentationDidDisappear(retention: .milliseconds(1))
    try await Task.sleep(nanoseconds: 100_000_000)
    XCTAssertEqual(viewModel.outcome, .idle)
  }

  func testManualMediaSearchOlderFailureCannotStopNewerLoading() async {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let oldGate = CompatibilityEndpointAsyncGate()
    let newGate = CompatibilityEndpointAsyncGate()
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "失败搜索",
      statusCode: 500,
      data: Data(#"{"message":"old failed"}"#.utf8),
      waitFor: oldGate
    )
    await CompatibilityEndpointURLProtocol.stub.setManualMediaResponse(
      title: "新搜索",
      data: Data(#"[{"tmdb_id":200,"title":"新结果","type":"电影"}]"#.utf8),
      waitFor: newGate
    )
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let viewModel = ManualMediaSearchViewModel(source: .themoviedb, apiService: service)
    viewModel.keyword = "失败搜索"
    let oldSearch = Task { @MainActor in await viewModel.search() }
    await oldGate.waitForWaiter()

    viewModel.keyword = "新搜索"
    let newSearch = Task { @MainActor in await viewModel.search() }
    await newGate.waitForWaiter()

    await oldGate.open()
    await oldSearch.value
    XCTAssertTrue(viewModel.isLoading)
    XCTAssertTrue(viewModel.items.isEmpty)

    await newGate.open()
    await newSearch.value
    XCTAssertFalse(viewModel.isLoading)
    XCTAssertEqual(viewModel.items.map(\.title), ["新结果"])
  }

  func testSubscribeNavigationMediaInfoUsesCanonicalMediaDetailRequestID() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"

    let media = Subscribe(
      name: "Canonical",
      type: "电影",
      tmdbid: 42,
      anilistid: 154_587,
      media_source: "custom",
      media_id: "native-9",
      mediaid: "legacy:7"
    ).navigationMediaInfo()

    _ = try await service.fetchMediaDetail(media: media)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0.hasPrefix("/api/v1/media/") }, [
      "/api/v1/media/native-9"
    ])
    let query = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/media/native-9")
    )
    XCTAssertEqual(query["media_source"], "custom")
    XCTAssertEqual(query["type_name"], "电影")
  }

  func testLookupSendsWebMetadataFallbackRegardlessOfBackendVersion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    let media = MediaInfo(tmdb_id: 42, title: "缺年份电影", type: "电影")
    for version in ["v3.0.4", "v3.0.7", "v3.0.10-1", "v3.1.0", "v9.0.0"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      _ = try await service.fetchSubscriptionLookup(media: media)
    }
    let queries = await CompatibilityEndpointURLProtocol.stub.matchingQueries(suffix: "/subscribe/media/42")
    XCTAssertEqual(queries.count, 5)
    for query in queries {
      let values = Self.queryValues(query)
      XCTAssertEqual(values["media_source"], "themoviedb")
      XCTAssertEqual(values["title"], "缺年份电影")
      XCTAssertEqual(values["mtype"], "电影")
      XCTAssertNil(values["year"])
    }
  }

  func testHandlerStopsKnownForkBugBeforeSendingRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    configureWriteUser(service, permission: .subscribe)
    let shares = try await service.fetchSubscriptionShares(path: "/subscribe/shares")
    let share = try XCTUnwrap(shares.first)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.4")
    let handler = SubscriptionHandler(apiService: service)
    XCTAssertFalse(handler.forkCapability.isAvailable)
    let result = await handler.fork(share: share)
    XCTAssertNil(result)
    XCTAssertEqual(handler.forkErrorMessage, handler.forkCapability.unavailableReason)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/subscribe/fork"))
    XCTAssertFalse(paths.contains("/api/v1/system/global"))

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.5")
    XCTAssertTrue(handler.forkCapability.isAvailable)
    XCTAssertNil(handler.forkErrorMessage)
    let allowed = await handler.fork(share: share)
    XCTAssertEqual(allowed, 901)
  }

  func testCentralForkCapabilityKeepsAffectedRangeExactAndUnknownAllowed() {
    for raw in ["v3.0.0", "v3.0.1", "v3.0.2", "v3.0.3", "v3.0.4", "3.0.4-1"] {
      let version = BackendVersion(raw)
      for state in [version, version.pending] {
        XCTAssertFalse(BackendCapabilities.capability(for: .forkSubscription, version: state).isAvailable, raw)
      }
    }
    for raw in [nil, "", "v3.0.5", "v3.1.0", "v3.0.4-beta", "v2.15.6", "v9.0.0"] {
      let version = BackendVersion(raw)
      for state in [version, version.pending] {
        XCTAssertTrue(BackendCapabilities.capability(for: .forkSubscription, version: state).isAvailable, raw ?? "nil")
      }
    }
  }

  func testUnknownVersionForkDoesNotRefreshOrOverwriteSharedSettings() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    configureWriteUser(service, permission: .subscribe)
    let shares = try await service.fetchSubscriptionShares(path: "/subscribe/shares")
    let share = try XCTUnwrap(shares.first)
    for version in [nil, "v3.0.4-beta"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      let handler = SubscriptionHandler(apiService: service)
      let result = await handler.fork(share: share)
      XCTAssertEqual(result, 901)
      XCTAssertEqual(service.settings?.BACKEND_VERSION, version)
    }
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0.hasSuffix("/subscribe/fork") }.count, 2)
    XCTAssertFalse(paths.contains("/api/v1/system/global"))
    XCTAssertFalse(paths.contains("/api/v1/system/global/user"))
  }

  func testSaveSubscriptionSendsOnlyWritableFields() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    configureWriteUser(service, permission: .subscribe)
    await CompatibilityEndpointURLProtocol.stub.reset()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.0")
    var subscribe = try JSONDecoder().decode(
      Subscribe.self,
      from: Data(
        #"{"id":44,"name":"原订阅","type":"电视剧","media_source":"themoviedb","media_id":"42","media_category_id":"tv-drama","media_category":"剧集","search_interval":24,"quality":"原规则","state":"R","username":"owner","episode_priority":{"1":100}}"#
          .utf8))
    let original = subscribe
    subscribe.quality = nil
    let result = try await service.saveSubscription(original: original, draft: subscribe)
    XCTAssertTrue(result.success)
    let body = try Self.jsonObject(await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/subscribe"))
    XCTAssertEqual(body["id"] as? Int, 44)
    XCTAssertNil(body["media_category_id"])
    XCTAssertNil(body["media_category"])
    XCTAssertNil(body["search_interval"])
    XCTAssertTrue(body["quality"] is NSNull)
    XCTAssertNil(body["state"])
    XCTAssertNil(body["username"])
    XCTAssertNil(body["episode_priority"])
  }

  func testSubscribeSheetSavePreservesUnchangedCategoryAndAppliesPathEdits() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "category-test-token"
    service.currentUserForTesting = Token(
      access_token: "category-test-token", token_type: "bearer",
      super_user: FlexibleBool(false), permissions: ["subscribe": true],
      user_id: 42, user_name: "category-test", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.0")

    let cases: [(response: String, edit: String?, expectedID: String?, expectedPath: String?)] = [
      (#"{"id":44,"name":"有编号","type":"电视剧","media_category_id":"tv-drama","media_category":"原分类"}"#,
       nil, "tv-drama", "原分类"),
      (#"{"id":44,"name":"有编号","type":"电视剧","media_category_id":"tv-drama","media_category":"原分类"}"#,
       "新分类", nil, "新分类"),
      (#"{"id":44,"name":"有编号","type":"电视剧","media_category_id":"tv-drama","media_category":"原分类"}"#,
       "", nil, nil),
      (#"{"id":44,"name":"旧订阅","type":"电视剧","media_category_id":null,"media_category":"原分类"}"#,
       nil, nil, "原分类"),
      (#"{"id":44,"name":"旧订阅","type":"电视剧","media_category_id":null,"media_category":"原分类"}"#,
       "新分类", nil, "新分类"),
      (#"{"id":44,"name":"旧订阅","type":"电视剧","media_category_id":null,"media_category":"原分类"}"#,
       "", nil, nil),
    ]
    for (index, testCase) in cases.enumerated() {
      await CompatibilityEndpointURLProtocol.stub.reset()
      await CompatibilityEndpointURLProtocol.stub.setSubscriptionActionsFail(false)
      let original = try JSONDecoder().decode(Subscribe.self, from: Data(testCase.response.utf8))
      let model = SubscribeSheetViewModel(subscribe: original, apiService: service)
      if let edit = testCase.edit { model.mediaCategoryText = edit }

      let saved = await model.save()
      XCTAssertTrue(saved, "case \(index)")
      let body = try Self.jsonObject(
        await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/subscribe"))
      if testCase.edit == nil {
        XCTAssertEqual(Set(body.keys), ["id"], "case \(index)：未编辑类别不重复提交")
        XCTAssertEqual(model.subscribe.media_category_id, testCase.expectedID)
        XCTAssertEqual(model.subscribe.media_category, testCase.expectedPath)
        continue
      }
      if let expectedID = testCase.expectedID {
        XCTAssertEqual(body["media_category_id"] as? String, expectedID, "case \(index)")
      } else {
        XCTAssertFalse(body.keys.contains("media_category_id"), "case \(index)：仅路径写入不能发旧或空编号")
      }
      if let expectedPath = testCase.expectedPath {
        XCTAssertEqual(body["media_category"] as? String, expectedPath, "case \(index)")
      } else {
        XCTAssertTrue(body["media_category"] is NSNull, "case \(index)")
      }
    }
  }

  func testSubscriptionShareGETThenForkPreservesCurrentIdentitySchema() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .subscribe)

    let shares = try await service.fetchSubscriptionShares(path: "/subscribe/shares")
    let share = try XCTUnwrap(shares.first)
    let stableId = share.id

    XCTAssertEqual(share.raw_id, 88)
    XCTAssertEqual(share.bangumiid, 404_804)
    XCTAssertEqual(share.anilistid, 154_587)
    XCTAssertEqual(share.media_source, "anilist")
    XCTAssertEqual(share.media_id, "154587")
    XCTAssertEqual(share.toMediaInfo().apiMediaId, "anilist:154587")

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.10-1")
    let subscriptionId = try await service.forkSubscription(share: share)

    XCTAssertEqual(subscriptionId, 901)
    XCTAssertEqual(share.id, stableId)
    let body = try Self.jsonObject(
      await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/subscribe/fork")
    )
    XCTAssertEqual(body["id"] as? Int, 88)
    XCTAssertEqual(body["bangumiid"] as? Int, 404_804)
    XCTAssertEqual(body["anilistid"] as? Int, 154_587)
    XCTAssertEqual(body["media_source"] as? String, "anilist")
    XCTAssertEqual(body["media_id"] as? String, "154587")
  }

  func testManualTransferPreviewUsesBackgroundFalseAndPreservesAniListIdentity() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)

    let form = ReorganizeForm(
      fileitem: FileItem(
        name: "episode.mkv",
        path: "/downloads/episode.mkv",
        type: "file",
        size: 1
      ),
      logid: 0,
      target_storage: "local",
      transfer_type: "copy",
      target_path: "/library",
      min_filesize: 0,
      scrape: true,
      from_history: false,
      type_name: "电视剧",
      anilistid: 154_587,
      media_source: "anilist",
      media_id: "154587",
      season: 1
    )

    let preview = try await service.previewManualTransfer(form: form)
    XCTAssertEqual(preview.summary, ManualTransferPreviewSummary(total: 1, success: 1, failed: 0))
    XCTAssertEqual(preview.items.first?.target, "/library/Show/S01E01.mkv")
    XCTAssertEqual(preview.message, "本地化预览完成")

    let previewQuery = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: "/transfer/manual")
    )
    let body = try Self.jsonObject(
      await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/transfer/manual")
    )
    XCTAssertEqual(previewQuery, ["background": "false"])
    XCTAssertEqual(body["preview"] as? Bool, true)
    XCTAssertEqual(body["media_source"] as? String, "anilist")
    XCTAssertEqual(body["media_id"] as? String, "154587")

    let queued = try await service.manualTransfer(form: form, background: true)
    let submittedImmediately = try await service.manualTransfer(form: form, background: false)
    XCTAssertTrue(queued.success)
    XCTAssertEqual(queued.items.map(\.state), [.accepted])
    XCTAssertTrue(submittedImmediately.success)
    XCTAssertEqual(submittedImmediately.items.map(\.state), [.completed])
    let queries =
      await CompatibilityEndpointURLProtocol.stub.matchingQueries(suffix: "/transfer/manual")
        .map(Self.queryValues)
    XCTAssertEqual(
      queries,
      [["background": "false"], ["background": "true"], ["background": "false"]]
    )
    let bodies =
      await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/transfer/manual")
    XCTAssertEqual(bodies.count, 3)
    for requestBody in bodies.dropFirst() {
      let submitBody = try Self.jsonObject(requestBody)
      XCTAssertFalse(submitBody.keys.contains("preview"))
      XCTAssertEqual(submitBody["media_source"] as? String, "anilist")
      XCTAssertEqual(submitBody["media_id"] as? String, "154587")
    }

    await CompatibilityEndpointURLProtocol.stub.setManualTransferOmitsSuccess(true)
    do {
      _ = try await service.previewManualTransfer(form: form)
      XCTFail("整理预览响应缺少 success 时必须按 Web 契约判定失败")
    } catch {}

    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true}"#.utf8),
      Data(#"{"success":true,"data":null}"#.utf8),
      Data(
        #"{"success":true,"data":{"summary":{"total":1,"success":1,"failed":0},"items":[{"source":"/downloads/episode.mkv","target":"/library/Show/S01E01.mkv"}]}}"#.utf8
      ),
    ])
    for diagnostic in ["缺少 data", "data 为 null", "条目缺少 success"] {
      do {
        _ = try await service.previewManualTransfer(form: form)
        XCTFail("整理预览响应\(diagnostic)时必须失败")
      } catch {}
    }
  }

  func testAddDownloadPreservesSiteTransportFieldsAcrossBothProductionEndpoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .search)

    let context = try JSONDecoder().decode(
      Context.self,
      from: Data(
        #"""
        {
          "media_info": {"tmdb_id": 42, "title": "测试媒体", "type": "电影"},
          "torrent_info": {
            "site": 1,
            "site_name": "测试站点",
            "site_cookie": "session=search-result",
            "site_ua": "MoviePilot-Site-UA",
            "site_proxy": true,
            "site_order": 1,
            "site_downloader": "site-downloader",
            "title": "测试资源",
            "enclosure": "https://example.test/resource.torrent",
            "size": 1024,
            "uploadvolumefactor": 1.0,
            "downloadvolumefactor": 0.0
          }
        }
        """#.utf8
      )
    )
    let torrent = try XCTUnwrap(context.torrent_info)
    let media = try XCTUnwrap(context.media_info)

    let withoutMedia = AddDownloadRequest(
      torrent_in: torrent,
      downloader: nil,
      save_path: nil,
      media_in: nil,
      tmdbid: nil,
      doubanid: nil,
      bangumiid: nil,
      anilistid: nil,
      media_source: nil,
      media_id: nil
    )
    let withMedia = AddDownloadRequest(
      torrent_in: torrent,
      downloader: "manual-downloader",
      save_path: nil,
      media_in: media,
      tmdbid: nil,
      doubanid: nil,
      bangumiid: nil,
      anilistid: nil,
      media_source: nil,
      media_id: nil
    )

    let withoutMediaResult = try await service.addDownload(payload: withoutMedia)
    let withMediaResult = try await service.addDownload(payload: withMedia)
    XCTAssertTrue(withoutMediaResult.success)
    XCTAssertTrue(withMediaResult.success)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let downloadPaths = paths.filter {
      $0 == "/api/v1/download/add" ||
        $0 == "/api/v1/download" ||
        $0 == "/api/v1/download/"
    }
    XCTAssertEqual(downloadPaths.first, "/api/v1/download/add")
    XCTAssertTrue(["/api/v1/download", "/api/v1/download/"].contains(downloadPaths.last ?? ""))
    XCTAssertEqual(downloadPaths.count, 2)
    let withoutMediaBodies =
      await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/download/add")
    let withMediaBodies =
      await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/download")
    let bodies = withoutMediaBodies + withMediaBodies
    XCTAssertEqual(bodies.count, 2)

    for bodyData in bodies {
      let body = try Self.jsonObject(bodyData)
      let torrentBody = try XCTUnwrap(body["torrent_in"] as? [String: Any])
      XCTAssertEqual(torrentBody["site_cookie"] as? String, "session=search-result")
      XCTAssertEqual(torrentBody["site_ua"] as? String, "MoviePilot-Site-UA")
      XCTAssertEqual(torrentBody["site_proxy"] as? Bool, true)
      XCTAssertEqual(torrentBody["site_downloader"] as? String, "site-downloader")
    }

    let withoutMediaBody = try Self.jsonObject(bodies[0])
    let withMediaBody = try Self.jsonObject(bodies[1])
    XCTAssertNil(withoutMediaBody["downloader"])
    // 未确认未识别资源时请求体不带 allow_unrecognized，旧后端与 v2 收到的形状不变。
    XCTAssertNil(withoutMediaBody["allow_unrecognized"])
    XCTAssertNil(withMediaBody["allow_unrecognized"])
    XCTAssertEqual(withMediaBody["downloader"] as? String, "manual-downloader")
    XCTAssertNotEqual(
      withMediaBody["downloader"] as? String,
      (withMediaBody["torrent_in"] as? [String: Any])?["site_downloader"] as? String
    )
  }

  func testReorganizePreviewMergesHistoryResponsesAndDeduplicatesItems() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(
        """
        {
          "success": true,
          "message_i18n": "第一批预览完成",
          "data": {
            "summary": {"total": 2, "success": 2, "failed": 0},
            "items": [
              {"source": "/downloads/a.mkv", "target": "/library/a.mkv", "success": true},
              {"source": "/downloads/a.mkv", "target": "/library/a.mkv", "success": true}
            ]
          }
        }
        """.utf8
      ),
      Data(#"{"success":false,"message_i18n":"第二批预览失败"}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let previewOutcome = await viewModel.preview()
    XCTAssertEqual(previewOutcome, .generated(allSucceeded: false))

    let preview = try XCTUnwrap(viewModel.previewData)
    XCTAssertEqual(preview.summary, ManualTransferPreviewSummary(total: 2, success: 1, failed: 1))
    XCTAssertEqual(preview.items.map(\.source), ["/downloads/a.mkv", "历史记录 82"])
    XCTAssertEqual(preview.items.last?.message, "第二批预览失败")
    XCTAssertEqual(viewModel.errorMessage, "预览完成，其中 1 项无法整理。")

    let queries =
      await CompatibilityEndpointURLProtocol.stub.matchingQueries(suffix: "/transfer/manual")
        .map(Self.queryValues)
    XCTAssertEqual(queries, [["background": "false"], ["background": "false"]])
    let bodies =
      await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/transfer/manual")
    let previewLogIds = try bodies.map {
      try XCTUnwrap(Self.jsonObject($0)["logid"] as? Int)
    }
    XCTAssertEqual(previewLogIds, [81, 82])
    let allPreviewBodies = try bodies.allSatisfy {
      let body = try Self.jsonObject($0)
      return body["preview"] as? Bool == true
        && !body.keys.contains("media_source")
        && !body.keys.contains("media_id")
    }
    XCTAssertTrue(allPreviewBodies)
  }

  func testReorganizeSubmitUsesBackgroundRequestsForEveryHistory() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true,"message_i18n":"已开始整理"}"#.utf8),
      Data(#"{"success":true,"message_i18n":"已开始整理"}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)
    XCTAssertTrue(submitted)

    let queries =
      await CompatibilityEndpointURLProtocol.stub.matchingQueries(suffix: "/transfer/manual")
        .map(Self.queryValues)
    XCTAssertEqual(queries, [["background": "true"], ["background": "true"]])
    let bodies =
      await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/transfer/manual")
    let submittedLogIds = try bodies.map {
      try XCTUnwrap(Self.jsonObject($0)["logid"] as? Int)
    }
    XCTAssertEqual(submittedLogIds, [81, 82])
    let allBodiesOmitPreview = try bodies.allSatisfy {
      try !Self.jsonObject($0).keys.contains("preview")
    }
    XCTAssertTrue(allBodiesOmitPreview)
  }

  func testMusicTransferSupportsHistoryReuseAndFileRecognitionModesLocally() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true,"message_i18n":"历史音乐整理已开始"}"#.utf8),
      Data(#"{"success":true,"message_i18n":"文件音乐识别已开始"}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)

    let historyReuse = ReorganizeForm(
      fileitem: nil,
      logid: 901,
      target_storage: "local",
      transfer_type: "copy",
      target_path: "/music",
      min_filesize: 0,
      scrape: false,
      from_history: true,
      type_name: "音乐"
    )
    let fileRecognition = ReorganizeForm(
      fileitem: FileItem(
        name: "track.mp3",
        path: "/downloads/music/track.mp3",
        type: "file",
        size: 1
      ),
      logid: 902,
      target_storage: "local",
      transfer_type: "copy",
      target_path: "/music",
      min_filesize: 0,
      scrape: true,
      from_history: false,
      type_name: "音乐"
    )

    let historyResult = try await service.manualTransfer(form: historyReuse, background: true)
    let fileResult = try await service.manualTransfer(form: fileRecognition, background: true)
    XCTAssertTrue(historyResult.success)
    XCTAssertTrue(fileResult.success)

    let queries =
      await CompatibilityEndpointURLProtocol.stub.matchingQueries(suffix: "/transfer/manual")
        .map(Self.queryValues)
    XCTAssertEqual(queries, [["background": "true"], ["background": "true"]])

    let bodies = await CompatibilityEndpointURLProtocol.stub.matchingBodies(suffix: "/transfer/manual")
    XCTAssertEqual(bodies.count, 2)
    let encodedBodies = try bodies.map(Self.jsonObject)

    XCTAssertEqual(encodedBodies[0]["logid"] as? Int, 901)
    XCTAssertEqual(encodedBodies[0]["type_name"] as? String, "音乐")
    XCTAssertEqual(encodedBodies[0]["from_history"] as? Bool, true)
    XCTAssertNil(encodedBodies[0]["fileitem"])
    XCTAssertNil(encodedBodies[0]["media_source"])
    XCTAssertNil(encodedBodies[0]["media_id"])

    XCTAssertEqual(encodedBodies[1]["logid"] as? Int, 902)
    XCTAssertEqual(encodedBodies[1]["type_name"] as? String, "音乐")
    XCTAssertEqual(encodedBodies[1]["from_history"] as? Bool, false)
    XCTAssertEqual(
      (encodedBodies[1]["fileitem"] as? [String: Any])?["path"] as? String,
      "/downloads/music/track.mp3"
    )
    XCTAssertNil(encodedBodies[1]["media_source"])
    XCTAssertNil(encodedBodies[1]["media_id"])
  }

  func testReorganizeSubmitStopsBeforeFirstMutationWhenHistoryValidationRejects() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    var validationCount = 0
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      validateBeforeSubmit: {
        validationCount += 1
        return "服务器记录有未知变化，请重试。"
      },
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)

    XCTAssertFalse(submitted)
    XCTAssertEqual(validationCount, 1)
    XCTAssertEqual(
      viewModel.mutationRetryMessage,
      "服务器记录有未知变化，请重试。"
    )
    let bodies = await CompatibilityEndpointURLProtocol.stub.matchingBodies(
      suffix: "/transfer/manual"
    )
    XCTAssertTrue(bodies.isEmpty)
  }

  func testReorganizeSubmitReportsPartialAcceptanceMessage() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true,"message_i18n":"已开始整理"}"#.utf8),
      Data(#"{"success":false}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)

    XCTAssertFalse(submitted)
    // 部分受理时明确报告“已提交整理”，不再误导为“没有开始”。
    XCTAssertEqual(viewModel.errorMessage, "部分文件已提交整理，请核对结果后单独处理未完成项。")
  }

  func testReorganizeSubmitPartialAcceptanceKeepsBackendFailureReason() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true,"message_i18n":"已开始整理"}"#.utf8),
      Data(#"{"success":false,"message_i18n":"目标目录不可用"}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)

    XCTAssertFalse(submitted)
    // 部分受理 + 后端错误信息时，先报部分成功，再附后端原因。
    XCTAssertEqual(
      viewModel.errorMessage,
      "部分文件已提交整理，请核对结果后单独处理未完成项。失败原因：目标目录不可用"
    )
  }

  func testReorganizeSubmitAllFailedDoesNotClaimPartialAcceptance() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":false}"#.utf8),
      Data(#"{"success":false}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)

    XCTAssertFalse(submitted)
    // 全部失败时不得使用“部分已提交”措辞。
    XCTAssertEqual(viewModel.errorMessage, "整理未受理，请核对整理记录。")
    XCTAssertTrue(viewModel.needsRefresh)
  }

  func testApiResponseLocalizedMessageTrimsThenFallsBack() {
    // message_i18n 全空白时不得遮蔽有效 message。
    let blankI18n = ApiResponse<String>(
      success: false,
      data: nil,
      message: "真实原因",
      message_i18n: "   "
    )
    XCTAssertEqual(blankI18n.localizedMessage, "真实原因")

    let validI18n = ApiResponse<String>(
      success: false,
      data: nil,
      message: "raw",
      message_i18n: "读取失败"
    )
    XCTAssertEqual(validI18n.localizedMessage, "读取失败")

    let blankOnly = ApiResponse<String>(
      success: false,
      data: nil,
      message: nil,
      message_i18n: " \n "
    )
    XCTAssertNil(blankOnly.localizedMessage)
  }

  func testMPHTTPStatusAndLocalizedReasonMatchForRequestsAndStreamOpens() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    let api = APIService.isolatedTestingInstance()
    api.baseURLForTesting = "https://session-refresh-tests.local"
    typealias Reason = APIError.TemporaryFailure
    let cases: [(Int, Reason?, APIError.WriteFailure)] = [
      (400, nil, .rejected), (404, nil, .rejected), (408, .timeout, .unknown), (409, nil, .rejected),
      (422, nil, .rejected), (429, .throttled, .rejected), (500, .server, .unknown), (502, .server, .unknown),
      (503, .server, .unknown), (504, .server, .unknown), (599, .server, .unknown),
    ]
    for (status, reason, writeFailure) in cases {
      let body = #"{"success":false,"message_i18n":"   ","detail":"404: 目标目录不可用"}"#
      for stream in [false, true] {
        let path = stream ? "/search/title/stream" : "/dashboard/storage"
        await stub.respond(path, status: status, json: body, headers: ["Retry-After": "30"])
        do {
          if stream {
            for try await _ in api.searchTitleStream(keyword: "测试", sites: nil) { XCTFail("不应交付事件") }
          } else {
            _ = try await api.fetchStorage()
          }
          XCTFail("应报告 HTTP \(status)")
        } catch let failure as APIError {
          guard case .httpStatus(let code, let message, _) = failure else {
            return XCTFail("错误分类不符 \(failure)")
          }
          XCTAssertEqual(code, status)
          XCTAssertEqual(message, "404: 目标目录不可用")
          XCTAssertEqual(failure.localizedDescription, message)
          XCTAssertEqual(failure.temporaryFailure, reason)
          XCTAssertEqual(failure.isTemporary, reason != nil)
          XCTAssertEqual(APIError.WriteFailure(failure), writeFailure)
          XCTAssertEqual(failure.isNotFound, status == 404)
          XCTAssertEqual(failure.retryAfter != nil, status == 429)
        }
      }
    }
    await stub.respond("/dashboard/storage", json: #"{"success":false,"message":"404: 目标目录不可用"}"#)
    do {
      _ = try await api.fetchStorage()
      XCTFail("业务拒绝应抛错")
    } catch let failure as APIError {
      guard case .serverMessage("404: 目标目录不可用") = failure else { return XCTFail("\(failure)") }
      XCTAssertFalse(failure.isTemporary)
      XCTAssertFalse(failure.isNotFound)
      XCTAssertEqual(APIError.WriteFailure(failure), .businessFailure)
    }
  }

  func testReorganizeSubmitFallsBackToMessageWhenMessageI18nIsBlank() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setManualTransferResponses([
      Data(#"{"success":true,"message_i18n":"已开始整理"}"#.utf8),
      Data(#"{"success":false,"message_i18n":"   ","message":"目标目录不可用"}"#.utf8),
    ])

    let service = APIService.testingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .manage)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    let viewModel = ReorganizeViewModel(
      logIds: [81, 82],
      fileItem: nil,
      apiService: service
    )

    let submitted = await viewModel.submit(background: true)

    XCTAssertFalse(submitted)
    // 空白 message_i18n 不得遮蔽有效 message。
    XCTAssertEqual(
      viewModel.errorMessage,
      "部分文件已提交整理，请核对结果后单独处理未完成项。失败原因：目标目录不可用"
    )
  }

  private func assertContainsSubsequence(
    _ expected: [String],
    in actual: [String],
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    var remaining = ArraySlice(expected)
    for path in actual where path == remaining.first {
      remaining.removeFirst()
      if remaining.isEmpty { return }
    }

    XCTFail(
      "Expected request paths to contain ordered subsequence \(expected), got \(actual)",
      file: file,
      line: line
    )
  }

  private func clearCredential(account: String) {
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    UserDefaults.standard.removeObject(forKey: account)
  }

  private func setCredential(account: String, value: String) {
    if !KeychainHelper.shared.save(value, service: "MoviePilot-TV", account: account) {
      UserDefaults.standard.set(value, forKey: account)
    }
  }

  /// 端点用例从已核实的账号发起写入，令牌、用户编号和权限必须属于同一会话。
  private func configureWriteUser(_ service: APIService, permission: UserPermissionKey) {
    let user = Token(
      access_token: "compat-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: [permission.rawValue: true], user_id: 42, user_name: "compat-user", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "https://compatibility-endpoint-tests.local", token: user.access_token, currentUser: user)
  }

  private static func jsonObject(_ data: Data?) throws -> [String: Any] {
    try XCTUnwrap(
      JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any]
    )
  }

  private static func queryValues(_ query: String?) -> [String: String] {
    guard let query,
      let components = URLComponents(string: "https://query.local/?\(query)")
    else { return [:] }
    return Dictionary(
      uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
        item.value.map { (item.name, $0) }
      }
    )
  }

  func testLegacyBackendSubscriptionUpdateSendsFullSnapshot() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    configureWriteUser(service, permission: .subscribe)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    let original = try JSONDecoder().decode(
      Subscribe.self,
      from:
        #"{"id":7,"name":"示例","type":"电视剧","sites":[1,2],"save_path":"/media/tv"}"#
        .data(using: .utf8)!)
    var draft = original
    draft.keyword = "新关键词"
    _ = try await service.saveSubscription(original: original, draft: draft)

    let captured = await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/subscribe")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(captured)) as? [String: Any])
    // v2 的 PUT 是整条替换，只改关键词也必须带上站点和保存路径，否则会被默认值覆盖。
    XCTAssertEqual(body["sites"] as? [Int], [1, 2])
    XCTAssertEqual(body["save_path"] as? String, "/media/tv")
    XCTAssertEqual(body["keyword"] as? String, "新关键词")
  }

  func testUnknownBackendVersionRejectsSubscriptionUpdate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    configureWriteUser(service, permission: .subscribe)
    await CompatibilityEndpointURLProtocol.stub.setPublicSettingsResponse(Data(#"{"BACKEND_VERSION":"未知版本"}"#.utf8))
    // 版本号损坏时无法确认后端是 v2 还是 v3；全量替换和稀疏变更都可能改坏数据，必须拒绝。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "未知版本")

    let original = try JSONDecoder().decode(
      Subscribe.self,
      from:
        #"{"id":7,"name":"示例","type":"电视剧","sites":[1,2],"save_path":"/media/tv"}"#
        .data(using: .utf8)!)
    var draft = original
    draft.keyword = "新关键词"
    do {
      _ = try await service.saveSubscription(original: original, draft: draft)
      XCTFail("Expected backendVersionUnavailable")
    } catch APIError.backendVersionUnavailable {
      // Expected.
    }
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasSuffix("/subscribe") })
  }

  func testColdStartWithoutLoadedSettingsRejectsSubscriptionUpdate() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    configureWriteUser(service, permission: .subscribe)
    await CompatibilityEndpointURLProtocol.stub.setPublicSettingsResponse(Data(#"{"success":false}"#.utf8))
    // 模拟 /system/global 失败或超时：版本读不到，不能猜协议写回旧草稿。
    service.settingsForTesting = nil

    let original = try JSONDecoder().decode(
      Subscribe.self,
      from: #"{"id":9,"name":"冷启动","type":"电视剧","sites":[3],"save_path":"/media/show"}"#
        .data(using: .utf8)!)
    var draft = original
    draft.keyword = "新关键词"
    do {
      _ = try await service.saveSubscription(original: original, draft: draft)
      XCTFail("Expected backendVersionUnavailable")
    } catch APIError.backendVersionUnavailable {
      // Expected.
    }
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasSuffix("/subscribe") })
  }

  /// v2 收到 v3 形状 `DELETE /subscribe/media/42?media_source=...` 会按原值 `mediaid == "42"` 匹配旧订阅、
  /// 不按季号过滤，没删到也返回成功；版本未知时两个媒体级入口都必须不发请求。
  func testUnknownBackendVersionRejectsMediaSubscriptionDelete() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    for backendVersion in [nil, "未知版本"] as [String?] {
      await CompatibilityEndpointURLProtocol.stub.reset()
      let service = APIService.isolatedTestingInstance()
      let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }

      configureWriteUser(service, permission: .subscribe)
      service.settingsForTesting = backendVersion.map { GlobalSettings(BACKEND_VERSION: $0) }
      await CompatibilityEndpointURLProtocol.stub.setPublicSettingsResponse(Data(#"{}"#.utf8))

      do {
        _ = try await service.deleteSubscriptionResult(
          media: MediaInfo(tmdb_id: 42, type: "电视剧"), season: 2)
        XCTFail("Expected backendVersionUnavailable for \(backendVersion ?? "nil")")
      } catch APIError.backendVersionUnavailable {
        // Expected.
      }
      do {
        _ = try await service.deleteSubscriptionResult(mediaId: "tmdb:42", season: 2)
        XCTFail("Expected backendVersionUnavailable for \(backendVersion ?? "nil")")
      } catch APIError.backendVersionUnavailable {
        // Expected.
      }
      let methods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
      XCTAssertFalse(methods.contains("DELETE"), "\(backendVersion ?? "nil")")

      // 按订阅 ID 删除两个版本同形，版本未知时照常执行。
      let deletedByID = try await service.deleteSubscription(id: 7)
      XCTAssertTrue(deletedByID)
      let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
      let allMethods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
      let deletes = zip(paths, allMethods).filter { $0.1 == "DELETE" }.map(\.0)
      XCTAssertEqual(deletes, ["/api/v1/subscribe/7"], "\(backendVersion ?? "nil")")
    }
  }

  func testMediaSubscriptionDeleteUsesResolvedProtocolShapeWithSeason() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let cases: [(version: String, path: String, query: String)] = [
      ("v2.15.6", "/api/v1/subscribe/media/tmdb:42", "season=2"),
      ("v3.2.9", "/api/v1/subscribe/media/42", "media_source=themoviedb&season=2"),
    ]
    for testCase in cases {
      await CompatibilityEndpointURLProtocol.stub.reset()
      let service = APIService.isolatedTestingInstance()
      let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }

      configureWriteUser(service, permission: .subscribe)
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: testCase.version)

      let result = try await service.deleteSubscriptionResult(
        media: MediaInfo(tmdb_id: 42, type: "电视剧"), season: 2)
      XCTAssertTrue(result.success, testCase.version)

      let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
      let methods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
      let queries = await CompatibilityEndpointURLProtocol.stub.requestQueries()
      let deletes = paths.indices.filter { methods[$0] == "DELETE" }
      XCTAssertEqual(deletes.map { paths[$0] }, [testCase.path], testCase.version)
      let query = deletes.first.flatMap { queries[$0] }
      XCTAssertEqual(
        query?.split(separator: "&").map(String.init).sorted(),
        testCase.query.split(separator: "&").map(String.init).sorted(),
        testCase.version)
    }
  }

  func testBaseSettingsApplyBackendVersionBeforeUserSettingsFinish() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    await CompatibilityEndpointURLProtocol.stub.setSubscriptionActionsFail(false)
    await CompatibilityEndpointURLProtocol.stub.setPublicSettingsResponse(
      #"{"success":true,"data":{"TMDB_IMAGE_DOMAIN":"image.tmdb.org","GLOBAL_IMAGE_CACHE":true,"BACKEND_VERSION":"v2.15.6","FRONTEND_VERSION":"v2.15.6"}}"#
        .data(using: .utf8)!)
    let userGate = CompatibilityEndpointAsyncGate()
    await CompatibilityEndpointURLProtocol.stub.setUserSettingsGate(userGate)

    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    configureWriteUser(service, permission: .subscribe)

    let fetch = Task { try await service.fetchSettings() }
    await userGate.waitForWaiter()
    // 用户设置仍在等待，基础版本已经发布，订阅写入应立即使用对应协议。
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v2.15.6")
    XCTAssertNil(service.settings?.USER_UNIQUE_ID)
    let original = try JSONDecoder().decode(
      Subscribe.self,
      from: #"{"id":42,"name":"基础设置","type":"电视剧","sites":[3],"save_path":"/media/base"}"#
        .data(using: .utf8)!)
    _ = try await service.saveSubscription(original: original, draft: original)
    let capturedBody = await CompatibilityEndpointURLProtocol.stub.requestBody(suffix: "/subscribe")
    let bodyData = try XCTUnwrap(capturedBody)
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    XCTAssertEqual(body["sites"] as? [Int], [3])
    XCTAssertEqual(body["save_path"] as? String, "/media/base")

    let success = try await service.searchSubscription(id: 41)
    XCTAssertTrue(success)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let methods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
    let index = try XCTUnwrap(paths.lastIndex(of: "/api/v1/subscribe/search/41"))
    XCTAssertEqual(methods[index], "GET")

    await userGate.open()
    let settings = try await fetch.value
    XCTAssertEqual(settings.BACKEND_VERSION, "v2.15.6")
    XCTAssertEqual(service.settings?.BACKEND_VERSION, "v2.15.6")
    XCTAssertEqual(service.settings?.USER_UNIQUE_ID, "compat-user")
  }

  func testLegacyDetailRequestAddsTitleAndYearFallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    let media = MediaInfo(
      source: "custom", media_id: "native-9", title: "示例片", type: "电影", year: "2024")
    _ = try await service.fetchMediaDetail(media: media)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let path = try XCTUnwrap(paths.last { $0.hasPrefix("/api/v1/media/") })
    let query = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: path))
    // v2 的媒体键识别失败后会按 title/year 走名称识别，Web 详情也一直带这两个参数。
    XCTAssertEqual(query["title"], "示例片")
    XCTAssertEqual(query["year"], "2024")
    XCTAssertEqual(query["type_name"], "电影")
    XCTAssertNil(query["media_source"])
  }

  func testUnresolvedDetailAddsTitleAndYearFallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = nil

    let media = MediaInfo(
      source: "custom", media_id: "native-9", title: "示例片", type: "电影", year: "2024")
    _ = try await service.fetchMediaDetail(media: media)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let path = try XCTUnwrap(paths.last { $0.hasPrefix("/api/v1/media/") })
    let query = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: path))
    // 未解析版本时仍按 v3 成对身份发；额外标题/年份让实际为 v2 的详情能走名称识别。
    XCTAssertEqual(query["media_source"], "custom")
    XCTAssertEqual(query["title"], "示例片")
    XCTAssertEqual(query["year"], "2024")
  }

  func testUnresolvedMediaServerExistsTreatsV2SuccessFalseAsMissing() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = nil

    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from:
        #"{"tmdb_id":42,"title":"电影","year":"2026","type":"电影"}"#
        .data(using: .utf8)!
    )
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":false,"data":{"item":{}}}"#.data(using: .utf8)!)

    let missing = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertNil(missing, "未解析版本下 v2 的 success=false 必须按未入库处理")
  }

  func testModernDetailRequestKeepsV3QueryShape() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let media = MediaInfo(
      source: "custom", media_id: "native-9", title: "示例片", type: "电影", year: "2024")
    _ = try await service.fetchMediaDetail(media: media)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    let path = try XCTUnwrap(paths.last { $0.hasPrefix("/api/v1/media/") })
    let query = Self.queryValues(
      await CompatibilityEndpointURLProtocol.stub.requestQuery(suffix: path))
    // v3 只按成对身份识别，不多发 title/year，保持现有请求形状。
    XCTAssertEqual(query["media_source"], "custom")
    XCTAssertEqual(query["type_name"], "电影")
    XCTAssertNil(query["title"])
    XCTAssertNil(query["year"])
  }

  func testLegacyBackendSkipsMediaSourceCatalogRequest() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")

    let sources = try await service.fetchMediaSources()
    XCTAssertTrue(sources.isEmpty)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/source"))
  }

  func testLegacyBackendTreatsMediaServerExistsMissAsAbsent() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    await CompatibilityEndpointURLProtocol.stub.reset()
    let service = APIService.isolatedTestingInstance()
    let snapshot = CompatibilityEndpointServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.baseURLForTesting = "https://compatibility-endpoint-tests.local"
    service.tokenForTesting = "compat-token"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.15.6")
    await CompatibilityEndpointURLProtocol.stub.setMediaServerExistsResponse(
      #"{"success":false,"message":"media not exists","data":{}}"#.data(using: .utf8)!)

    let media = try JSONDecoder().decode(
      MediaInfo.self,
      from: #"{"tmdb_id":42,"title":"电影","year":"2026","type":"电影"}"#.data(using: .utf8)!)

    let exists = try await service.fetchMediaServerItemRef(media: media)
    XCTAssertNil(exists)
  }
}

@MainActor
private struct CompatibilityEndpointServiceSnapshot {
  let baseURL: String
  let token: String?
  let currentUser: Token?
  let settings: GlobalSettings?
  let useImageCache: Bool
  let serverURLDefaults: String?
  let tokenKeychain: String?
  let tokenDefaults: String?
  let currentUserKeychain: String?
  let currentUserDefaults: String?
  let usernameKeychain: String?
  let usernameDefaults: String?
  let passwordKeychain: String?
  let passwordDefaults: String?
  let persistence: APIServicePersistenceSnapshot

  @MainActor
  static func capture(service: APIService) -> CompatibilityEndpointServiceSnapshot {
    CompatibilityEndpointServiceSnapshot(
      baseURL: service.baseURL,
      token: service.token,
      currentUser: service.currentUser,
      settings: service.settings,
      useImageCache: service.useImageCache,
      serverURLDefaults: UserDefaults.standard.string(forKey: "serverURL"),
      tokenKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "accessToken"),
      tokenDefaults: UserDefaults.standard.string(forKey: "accessToken"),
      currentUserKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "currentUser"),
      currentUserDefaults: UserDefaults.standard.string(forKey: "currentUser"),
      usernameKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "username"),
      usernameDefaults: UserDefaults.standard.string(forKey: "username"),
      passwordKeychain: KeychainHelper.shared.read(service: "MoviePilot-TV", account: "password"),
      passwordDefaults: UserDefaults.standard.string(forKey: "password"),
      persistence: service.persistenceSnapshotForTesting()
    )
  }

  @MainActor
  func restore(to service: APIService) {
    service.replaceSessionForTesting(
      baseURL: baseURL,
      token: token,
      currentUser: currentUser
    )
    service.settingsForTesting = settings
    service.useImageCache = useImageCache
    service.restorePersistenceSnapshotForTesting(persistence)
    restoreDefaults(value: serverURLDefaults, forKey: "serverURL")
    restoreCredential(account: "accessToken", keychainValue: tokenKeychain, defaultsValue: tokenDefaults)
    restoreCredential(
      account: "currentUser",
      keychainValue: currentUserKeychain,
      defaultsValue: currentUserDefaults
    )
    restoreCredential(account: "username", keychainValue: usernameKeychain, defaultsValue: usernameDefaults)
    restoreCredential(account: "password", keychainValue: passwordKeychain, defaultsValue: passwordDefaults)
  }

  @MainActor
  private func restoreDefaults(value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  @MainActor
  private func restoreCredential(account: String, keychainValue: String?, defaultsValue: String?) {
    if let keychainValue {
      _ = KeychainHelper.shared.save(keychainValue, service: "MoviePilot-TV", account: account)
    } else {
      _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    }
    restoreDefaults(value: defaultsValue, forKey: account)
  }

}

private actor CompatibilityEndpointURLProtocolStub {
  private var requests: [URLRequest] = []
  private var requestBodies: [Data?] = []
  private var publicSettingsResponse: Data?
  private var publicSettingsGate: CompatibilityEndpointAsyncGate?
  private var manualTransferResponses: [Data] = []
  private var userSettingsFailureStatusCode: Int?
  private var userSettingsGate: CompatibilityEndpointAsyncGate?
  private var manualTransferOmitsSuccess = false
  private var subscriptionActionsFail: Bool?
  private var subscriptionLookupResponse: Data?
  private var manualMediaResponses: [String: CompatibilityEndpointStubResponse] = [:]
  private var mediaServerExistsResponse: Data?
  private var downloadPathsResponse: Data?
  private var storageDirectoriesResponse: Data?
  private var publicDirectoriesResponse: Data?
  private var detailLoadResponses: [String: CompatibilityEndpointStubResponse] = [:]
  private var mediaMappingResponse: Data?
  private var mediaMappingGate: CompatibilityEndpointAsyncGate?
  private var mediaMappingMatchResponse: Data?
  private var mediaMappingMatchStatusCode: Int?
  private var mediaMappingMatchGate: CompatibilityEndpointAsyncGate?

  func reset() {
    requests.removeAll()
    requestBodies.removeAll()
    publicSettingsResponse = nil
    publicSettingsGate = nil
    manualTransferResponses.removeAll()
    userSettingsFailureStatusCode = nil
    userSettingsGate = nil
    manualTransferOmitsSuccess = false
    subscriptionActionsFail = nil
    subscriptionLookupResponse = nil
    manualMediaResponses.removeAll()
    mediaServerExistsResponse = nil
    downloadPathsResponse = nil
    storageDirectoriesResponse = nil
    publicDirectoriesResponse = nil
    detailLoadResponses.removeAll()
    mediaMappingResponse = nil
    mediaMappingGate = nil
    mediaMappingMatchResponse = nil
    mediaMappingMatchStatusCode = nil
    mediaMappingMatchGate = nil
  }

  func setMediaMappingMatchResponse(
    _ response: Data?, statusCode: Int = 200, waitFor gate: CompatibilityEndpointAsyncGate? = nil
  ) {
    mediaMappingMatchResponse = response
    mediaMappingMatchStatusCode = statusCode
    mediaMappingMatchGate = gate
  }

  func setDetailLoadResponse(
    _ response: Data, path: String, waitFor gate: CompatibilityEndpointAsyncGate? = nil
  ) {
    detailLoadResponses[path] = CompatibilityEndpointStubResponse(
      statusCode: 200, data: response, gate: gate)
  }

  func setMediaMappingResponse(_ response: Data?, waitFor gate: CompatibilityEndpointAsyncGate? = nil) {
    mediaMappingResponse = response
    mediaMappingGate = gate
  }

  func setMediaServerExistsResponse(_ response: Data?) {
    mediaServerExistsResponse = response
  }

  func setDownloadPathsResponse(_ response: Data?) {
    downloadPathsResponse = response
  }

  func setStorageDirectoriesResponse(_ response: Data?) {
    storageDirectoriesResponse = response
  }

  func setPublicDirectoriesResponse(_ response: Data?) {
    publicDirectoriesResponse = response
  }

  func setUserSettingsFailure(statusCode: Int?) {
    userSettingsFailureStatusCode = statusCode
  }

  func setUserSettingsGate(_ gate: CompatibilityEndpointAsyncGate?) {
    userSettingsGate = gate
  }

  func setPublicSettingsResponse(_ response: Data?, waitFor gate: CompatibilityEndpointAsyncGate? = nil) {
    publicSettingsResponse = response
    publicSettingsGate = gate
  }

  func setManualTransferOmitsSuccess(_ enabled: Bool) {
    manualTransferOmitsSuccess = enabled
  }

  func setManualTransferResponses(_ responses: [Data]) {
    manualTransferResponses = responses
  }

  func setSubscriptionActionsFail(_ fail: Bool) {
    subscriptionActionsFail = fail
  }

  func setSubscriptionLookupResponse(_ response: Data?) {
    subscriptionLookupResponse = response
  }

  func setManualMediaResponse(
    title: String,
    statusCode: Int = 200,
    data: Data,
    waitFor gate: CompatibilityEndpointAsyncGate? = nil
  ) {
    manualMediaResponses[title] = CompatibilityEndpointStubResponse(
      statusCode: statusCode,
      data: data,
      gate: gate
    )
  }

  func requestPaths() -> [String] {
    requests.map { $0.url?.path ?? "" }
  }

  func authorizationHeaders(for path: String) -> [String?] {
    requests.filter { $0.url?.path == path }.map { $0.value(forHTTPHeaderField: "Authorization") }
  }

  func requestMethods() -> [String] {
    requests.map { $0.httpMethod ?? "" }
  }

  func requestQueries() -> [String?] {
    requests.map { $0.url?.query }
  }

  func matchingQueries(suffix: String) -> [String?] {
    requests.indices.compactMap {
      requests[$0].url?.path.hasSuffix(suffix) == true
        ? .some(requests[$0].url?.query)
        : nil
    }
  }

  func matchingBodies(suffix: String) -> [Data?] {
    requests.indices.compactMap {
      requests[$0].url?.path.hasSuffix(suffix) == true
        ? .some(requestBodies[$0])
        : nil
    }
  }

  func requestBody(suffix: String) -> Data? {
    guard let index = requests.indices.last(where: {
      requests[$0].url?.path.hasSuffix(suffix) == true
    }) else { return nil }
    return requestBodies[index]
  }

  func requestQuery(suffix: String) -> String? {
    requests.last(where: { $0.url?.path.hasSuffix(suffix) == true })?.url?.query
  }

  func response(for request: URLRequest) async throws -> (HTTPURLResponse, Data) {
    requests.append(request)
    let body = request.readBodyForTesting()
    requestBodies.append(body)
    guard let url = request.url else {
      throw URLError(.badURL)
    }

    let data: Data
    let statusCode: Int
    if url.path == "/api/v1/system/global" {
      if let publicSettingsGate { await publicSettingsGate.wait() }
      statusCode = 200
      data = publicSettingsResponse
        ?? #"{"success":true,"data":{"TMDB_IMAGE_DOMAIN":"image.tmdb.org","GLOBAL_IMAGE_CACHE":true,"BACKEND_VERSION":"v2.13.14","FRONTEND_VERSION":"v2.13.15"}}"#
          .data(using: .utf8)!
    } else if url.path == "/api/v1/system/global/user" {
      if let userSettingsGate { await userSettingsGate.wait() }
      if let userSettingsFailureStatusCode {
        statusCode = userSettingsFailureStatusCode
        data = #"{"success":false,"message":"not found"}"#.data(using: .utf8)!
      } else {
        statusCode = 200
        data =
          #"{"success":true,"data":{"AI_AGENT_ENABLE":true,"RECOGNIZE_SOURCE":"douban","USER_UNIQUE_ID":"compat-user","SUBSCRIBE_SHARE_MANAGE":true}}"#
          .data(using: .utf8)!
      }
    } else if url.path == "/api/v1/mediaserver/exists" {
      statusCode = 200
      data =
        mediaServerExistsResponse
        ?? #"{"success":true,"data":{"item":{"id":"library/42"}}}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/media/mapping" {
      if let mediaMappingGate { await mediaMappingGate.wait() }
      statusCode = 200
      data = mediaMappingResponse ?? #"{"success":true,"data":null}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/media/mapping/match" {
      // 按请求到达时的配置冻结回包。等待期间可以为换票后的下一次查询准备不同的结果。
      statusCode = mediaMappingMatchStatusCode ?? 200
      data = mediaMappingMatchResponse ?? #"{"success":true,"data":null}"#.data(using: .utf8)!
      if let mediaMappingMatchGate { await mediaMappingMatchGate.wait() }
    } else if let detailResponse = detailLoadResponses[url.path] {
      if let gate = detailResponse.gate { await gate.wait() }
      statusCode = detailResponse.statusCode
      data = detailResponse.data
    } else if url.path == "/api/v1/anilist/credits/154587" {
      statusCode = 200
      data = #"[{"source":"anilist","id":95097,"name":"种崎敦美"}]"#.data(using: .utf8)!
    } else if url.path == "/api/v1/anilist/recommend/154587" {
      statusCode = 200
      data = #"[{"source":"anilist","anilist_id":20954,"title":"声之形","type":"电影"}]"#.data(using: .utf8)!
    } else if url.path == "/api/v1/media/search" {
      let title = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == "title" })?
        .value
      if let title, let stubbed = manualMediaResponses[title] {
        if let gate = stubbed.gate {
          await gate.wait()
        }
        statusCode = stubbed.statusCode
        data = stubbed.data
      } else {
        statusCode = 200
        data =
          #"[{"source":"anilist","media_id":"154587","tmdb_id":42,"anilist_id":154587,"title":"葬送的芙莉莲","type":"电视剧","year":"2023"}]"#
          .data(using: .utf8)!
      }
    } else if url.path == "/api/v1/media/recognize" {
      // 识别结果回显查询的片名（去掉末尾拼上的年份），不带年份：这里的用例测映射与回退流程，
      // 片名和年份核对见 `TmdbRecognitionPositiveIDTests`。
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
        .queryItems?
        .first(where: { $0.name == "title" })?
        .value ?? ""
      let echoedTitle = query.replacingOccurrences(
        of: #"\s+\d{4}$"#, with: "", options: .regularExpression)
      statusCode = 200
      data = try! JSONSerialization.data(withJSONObject: [
        "media_info": [
          "source": "themoviedb", "tmdb_id": 209867, "title": echoedTitle, "type": "电视剧",
        ]
      ])
    } else if url.path == "/api/v1/subscribe/shares" && request.httpMethod == "GET" {
      statusCode = 200
      data =
        #"[{"id":88,"share_title":"官方分享","type":"电视剧","tmdbid":42,"bangumiid":404804,"anilistid":154587,"media_source":"anilist","media_id":"154587"}]"#
        .data(using: .utf8)!
    } else if url.path == "/api/v1/subscribe/fork" && request.httpMethod == "POST" {
      statusCode = 200
      data = #"{"success":true,"data":{"id":901}}"#.data(using: .utf8)!
    } else if url.path.hasPrefix("/api/v1/subscribe/media/") && request.httpMethod == "GET" {
      statusCode = 200
      data = subscriptionLookupResponse ?? #"{}"#.data(using: .utf8)!
    } else if url.path == "/api/v1/transfer/manual" {
      statusCode = 200
      if !manualTransferResponses.isEmpty {
        data = manualTransferResponses.removeFirst()
      } else {
        guard let body, let payload = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { throw URLError(.badServerResponse) }
        let successField = manualTransferOmitsSuccess ? "" : #""success":true,"#
        // 预览与前台提交都带 background=false，只有请求体的 preview 能区分两种回包。
        if payload["preview"] as? Bool == true {
          data = Data(
            """
            {\(successField)"message_i18n":"本地化预览完成","data":{"summary":{"total":1,"success":1,"failed":0},"items":[{"source":"/downloads/episode.mkv","target":"/library/Show/S01E01.mkv","success":true,"season":1,"episode":1}],"message":"预览完成"}}
            """.utf8
          )
        } else {
          let background = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "background" }?.value == "true"
          let state = background ? "accepted" : "completed"
          data = Data(
            """
            {\(successField)"data":{"items":[{"state":"\(state)","success":true,"source":"/downloads/episode.mkv"}]}}
            """.utf8
          )
        }
      }
    } else if let subscriptionActionsFail,
      url.path.hasPrefix("/api/v1/subscribe/status/")
        || url.path.hasPrefix("/api/v1/subscribe/search/")
        || url.path.hasPrefix("/api/v1/subscribe/reset/")
    {
      statusCode = 200
      data =
        subscriptionActionsFail
        ? #"{"success":false,"message":"raw subscription error","message_i18n":"订阅不存在","data":{}}"#
          .data(using: .utf8)!
        : #"{"success":true,"message":null,"message_i18n":null,"data":{}}"#
          .data(using: .utf8)!
    } else if url.path == "/api/v1/download/paths", let downloadPathsResponse {
      statusCode = 200
      data = downloadPathsResponse
    } else if url.path == "/api/v1/storage/directories", let storageDirectoriesResponse {
      statusCode = 200
      data = storageDirectoriesResponse
    } else if url.path == "/api/v1/system/setting/public/Directories",
      let publicDirectoriesResponse
    {
      statusCode = 200
      data = publicDirectoriesResponse
    } else {
      statusCode = 200
      data = #"{"success":true,"data":{"value":[]}}"#.data(using: .utf8)!
    }
    let response = HTTPURLResponse(
      url: url,
      statusCode: statusCode,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    return (response, data)
  }
}

@MainActor
private final class CompatibilityEndpointReleaseFlag {
  var isReleased = false
}

private struct CompatibilityEndpointStubResponse: Sendable {
  let statusCode: Int
  let data: Data
  let gate: CompatibilityEndpointAsyncGate?
}

private actor CompatibilityEndpointAsyncGate {
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    guard !isOpen else { return }
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func waitForWaiter() async {
    while waiters.isEmpty {
      await Task.yield()
    }
  }

  func open() {
    isOpen = true
    let pending = waiters
    waiters.removeAll()
    pending.forEach { $0.resume() }
  }
}

private final class CompatibilityEndpointURLProtocol: URLProtocol {
  static let stub = CompatibilityEndpointURLProtocolStub()
  private var loadingTask: Task<Void, Never>?

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "compatibility-endpoint-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let context = CompatibilityEndpointURLProtocolTaskContext(
      request: request,
      clientBox: CompatibilityEndpointURLProtocolClientBox(protocolInstance: self, client: client)
    )
    loadingTask = CompatibilityEndpointURLProtocol.makeLoadingTask(for: context)
  }

  private static func makeLoadingTask(for context: CompatibilityEndpointURLProtocolTaskContext)
    -> Task<Void, Never>
  {
    Task {
      do {
        let (response, data) = try await Self.stub.response(for: context.request)
        guard !Task.isCancelled else { return }
        context.clientBox.succeed(response: response, data: data)
      } catch {
        guard !Task.isCancelled else { return }
        context.clientBox.fail(error)
      }
    }
  }

  override func stopLoading() {
    loadingTask?.cancel()
    loadingTask = nil
  }
}

private final class CompatibilityEndpointURLProtocolTaskContext: @unchecked Sendable {
  let request: URLRequest
  let clientBox: CompatibilityEndpointURLProtocolClientBox

  init(request: URLRequest, clientBox: CompatibilityEndpointURLProtocolClientBox) {
    self.request = request
    self.clientBox = clientBox
  }
}

private final class CompatibilityEndpointURLProtocolClientBox: @unchecked Sendable {
  private let protocolInstance: URLProtocol
  private let client: URLProtocolClient?

  init(protocolInstance: URLProtocol, client: URLProtocolClient?) {
    self.protocolInstance = protocolInstance
    self.client = client
  }

  func succeed(response: HTTPURLResponse, data: Data) {
    client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(protocolInstance, didLoad: data)
    client?.urlProtocolDidFinishLoading(protocolInstance)
  }

  func fail(_ error: Error) {
    client?.urlProtocol(protocolInstance, didFailWithError: error)
  }
}

@MainActor
final class MediaMappingTests: XCTestCase {
  private func configure(
    _ service: APIService,
    backendVersion: String,
    currentUser: Token? = nil,
    baseURL: String = "https://compatibility-endpoint-tests.local"
  ) throws {
    service.replaceSessionForTesting(
      baseURL: baseURL, token: "token", currentUser: currentUser ?? Token(
        access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: 41, user_name: "viewer", avatar: nil))
    service.settingsForTesting = try JSONDecoder().decode(
      GlobalSettings.self,
      from: Data("{\"BACKEND_VERSION\":\"\(backendVersion)\"}".utf8)
    )
  }

  private func installStub() {
    XCTAssertTrue(APIService.installURLProtocolForTesting(CompatibilityEndpointURLProtocol.self))
  }

  private func configureSubscriber(_ service: APIService, backendVersion: String) throws {
    let subscriber = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "subscribe": true],
      user_id: 42,
      user_name: "subscriber",
      avatar: nil
    )
    try configure(service, backendVersion: backendVersion, currentUser: subscriber)
  }

  private func configureSearcher(_ service: APIService, backendVersion: String) throws {
    let searcher = Token(
      access_token: "token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true],
      user_id: 43,
      user_name: "searcher",
      avatar: nil
    )
    try configure(service, backendVersion: backendVersion, currentUser: searcher)
  }

  /// 默认入口把点击时的会话快照传进查找。原实例失效后，排队的查找不能再发出请求。
  func testMappedTargetSkipsRequestWhenClickSessionIsStale() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let clickSnapshot = service.sessionSnapshot()
    service.replaceSessionForTesting(
      baseURL: "https://compatibility-endpoint-tests.local",
      token: "refreshed-token",
      currentUser: nil)
    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")

    let target = try await MediaActionHandler.mappedTMDBTarget(
      for: item, apiService: service, expectedSession: clickSnapshot)
    XCTAssertNil(target)

    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/mapping"))
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"))
  }

  func testFetchMediaMappingDecodesHitAndSendsContractQuery() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )

    let mapping = try await service.fetchMediaMapping(
      identity: MediaIdentity(source: "douban", mediaId: "123"),
      type: "电视剧",
      season: 2
    )

    XCTAssertEqual(mapping?.tmdb_id, 456)
    XCTAssertEqual(mapping?.tmdb_type, "tv")
    XCTAssertEqual(mapping?.tmdb_season, 3)
    let queries = await CompatibilityEndpointURLProtocol.stub.matchingQueries(
      suffix: "/media/mapping"
    ).compactMap { $0 }
    let query = try XCTUnwrap(queries.last)
    XCTAssertTrue(query.contains("media_source=douban"))
    XCTAssertTrue(query.contains("media_id=123"))
    XCTAssertTrue(query.contains("type=tv"))
    XCTAssertTrue(query.contains("season=2"))
  }

  func testFetchMediaMappingTreatsNullDataAsMiss() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null,"message":"未找到对应的 TMDB 关系"}"#.utf8)
    )

    let identity = MediaIdentity(source: "douban", mediaId: "123")
    let first = try await service.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
    let second = try await service.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)

    XCTAssertNil(first)
    XCTAssertNil(second)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
  }

  func testFetchMediaMappingRejectsExplicitFailure() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":false,"message":"mapping failed"}"#.utf8)
    )

    do {
      _ = try await service.fetchMediaMapping(
        identity: MediaIdentity(source: "douban", mediaId: "123"),
        type: "电视剧",
        season: 2
      )
      XCTFail("Expected an explicit failure")
    } catch {
      guard case APIError.serverMessage(let message) = error else {
        XCTFail("Expected serverMessage, got \(error)")
        return
      }
      XCTAssertEqual(message, "mapping failed")
    }
  }

  func testFetchMediaMappingIsGatedBeforeV327() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.6")

    let mapping = try await service.fetchMediaMapping(
      identity: MediaIdentity(source: "douban", mediaId: "123"),
      type: "电视剧",
      season: 2
    )

    XCTAssertNil(mapping)
    XCTAssertFalse(service.supportsSharedMediaMapping)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.isEmpty)
  }

  /// POST 查到后，晚到的 GET 空结果也会复查到刚确认的关系；之后的 GET 仍先命中确认关系，不再发请求。
  func testConfirmedMappingWinsOverLateGETMiss() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let getGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8), waitFor: getGate)
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let identity = MediaIdentity(source: "douban", mediaId: "123")

    let lateGET = Task {
      try await service.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
    }
    await getGate.waitForWaiter()
    let matched = try await service.fetchMediaMappingMatch(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(matched?.tmdb_id, 456)
    await getGate.open()
    let lateResult = try await lateGET.value
    XCTAssertEqual(lateResult?.tmdb_id, 456, "晚到的 GET 空结果也会复查到刚确认的关系")

    let confirmed = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(confirmed?.tmdb_id, 456)
    XCTAssertEqual(confirmed?.tmdb_season, 3)

    let paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping/match" }.count, 1)
  }

  /// 同键 GET 晚于 POST 返回、只带整剧回退时，不能覆盖 POST 已确认的分季结果；GET 的调用方也拿到确认结果。
  func testLateSeasonFallbackDoesNotReplaceConfirmedTarget() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let getGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":null,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":1}}"#
          .utf8),
      waitFor: getGate)
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":4}}"#
          .utf8))
    let identity = MediaIdentity(source: "douban", mediaId: "123")

    let lateGET = Task {
      try await service.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
    }
    await getGate.waitForWaiter()
    let matched = try await service.fetchMediaMappingMatch(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(matched?.tmdb_season, 4)
    await getGate.open()

    let lateResult = try await lateGET.value
    XCTAssertEqual(lateResult?.tmdb_season, 4, "回退不能覆盖已确认的分季结果")
    let season = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(season?.tmdb_season, 4)
    let seasonOne = await service.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 1)
    let seasonFour = await service.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 4)
    XCTAssertNil(seasonOne)
    XCTAssertEqual(seasonFour?.mediaID, "123")
  }

  /// 确认关系按服务器隔离、不按账号：同一台服务器换账号继续用，换服务器要重新查。
  func testConfirmedMappingIsReusedAcrossAccountsButNotAcrossServers() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    let firstAccount = Token(
      access_token: "token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 501, user_name: "first", avatar: nil)
    try configure(service, backendVersion: "v3.2.9", currentUser: firstAccount)
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let identity = MediaIdentity(source: "douban", mediaId: "123")
    let first = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(first?.tmdb_id, 456)

    // 同一台服务器换账号：作用域缓存整体拆除，确认关系仍可用，不再请求。
    let secondAccount = Token(
      access_token: "second-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 502, user_name: "second", avatar: nil)
    try configure(service, backendVersion: "v3.2.9", currentUser: secondAccount)
    await stub.reset()
    await stub.setMediaMappingResponse(Data(#"{"success":true,"data":null}"#.utf8))
    let sameServer = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(sameServer?.tmdb_id, 456)
    var paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 0)

    // 换服务器：确认关系不能串用，必须重新查询。
    try configure(
      service, backendVersion: "v3.2.9", currentUser: secondAccount,
      baseURL: "https://compatibility-endpoint-tests.local:444")
    let otherServer = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertNil(otherServer)
    paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
  }

  /// 确认关系写盘：新实例（模拟重启）在同一台服务器上直接命中，不再请求。
  func testConfirmedMappingSurvivesANewServiceInstance() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("MediaMapping-restart-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: fileURL) }
    let identity = MediaIdentity(source: "douban", mediaId: "123")
    let mappingJSON = Data(
      #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
        .utf8)

    let writerRoot = APIService.isolatedManager(mediaStores: ServerMediaStores(mappingFileURL: fileURL))
    let writer = writerRoot.current
    try configure(writer, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(mappingJSON)
    _ = try await writer.fetchMediaMapping(identity: identity, type: "电视剧", season: 2)
    await writer.mediaMappingStore.flush()

    await stub.reset()
    await stub.setMediaMappingResponse(Data(#"{"success":true,"data":null}"#.utf8))
    let readerRoot = APIService.isolatedManager(mediaStores: ServerMediaStores(mappingFileURL: fileURL))
    let reader = readerRoot.current
    try configure(reader, backendVersion: "v3.2.9")
    let restored = try await reader.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(restored?.tmdb_id, 456)
    let paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 0)
  }

  /// 整剧请求回包只带 `tmdb_season` 时，正向仍把它当选季提示；反查另要分季证据。
  func testWholeShowRequestKeepsForwardSeasonHintWithoutReverseEvidence() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":null,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123", title: "测试剧", type: "电视剧")

    let resolution = try await MediaActionHandler.sharedTMDBTarget(
      for: item, apiService: service)
    let target = try XCTUnwrap(resolution?.target)
    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertEqual(target.season, 3)
    XCTAssertEqual(target.tmdbSeasonHint, 3)

    let reverse = await service.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3)
    XCTAssertNil(reverse, "整剧回包里的季号不能当反查证据")
  }

  /// 共享识别门禁关掉后不再读确认关系，即使缓存里已经有。
  func testConfirmedMappingIsIgnoredBelowSharedMappingVersion() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let identity = MediaIdentity(source: "douban", mediaId: "123")
    let confirmed = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    XCTAssertEqual(confirmed?.tmdb_id, 456)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    await stub.reset()
    await stub.setMediaMappingResponse(Data(#"{"success":true,"data":null}"#.utf8))
    let gated = try await service.fetchMediaMapping(
      identity: identity, type: "电视剧", season: 2)
    let reverse = await service.confirmedSource(
      source: "douban", tmdbType: "tv", tmdbID: 456, tmdbSeason: 3)
    XCTAssertNil(gated)
    XCTAssertNil(reverse)
    let paths = await stub.requestPaths()
    XCTAssertTrue(paths.isEmpty)
  }

  /// 焦点预载先读确认关系：不再发 GET；默认入口直接推入 TMDB 页，确认关系带上目标季。
  func testFocusPreloadAndDefaultOpenUseConfirmedMappingWithoutGET() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(Data(#"{"success":true,"data":null}"#.utf8))
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    _ = try await service.fetchMediaMappingMatch(
      identity: MediaIdentity(source: "douban", mediaId: "123"), type: "电视剧", season: 2)

    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123", title: "测试剧", type: "电视剧",
      season: 2)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.preloadIfNeeded(for: item))
    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: item))
    XCTAssertEqual(confirmed.tmdb_id, 456)
    XCTAssertEqual(confirmed.season, 3)

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id), "直接打开 TMDB 页，不再先推来源页")
    guard case .media(let target) = try XCTUnwrap(entry.route) else {
      return XCTFail("应直接打开 TMDB 详情页")
    }
    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertEqual(target.season, 3)

    let paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 0)
  }

  func testActionHandlerPrefersSharedMappingAndKeepsTargetSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let first = await handler.getTMDBJumpTarget(for: item)
    let second = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(first?.tmdb_id, 456)
    XCTAssertEqual(first?.type, "电视剧")
    XCTAssertEqual(first?.season, 3)
    XCTAssertEqual(first?.source, "tmdb")
    XCTAssertEqual(second?.tmdb_id, 456)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testActionHandlerMappingTargetCarriesRouteOrigin() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.source, "douban")
    XCTAssertEqual(origin.mediaID, "123")
    XCTAssertEqual(origin.sourceType, "tv")
    XCTAssertEqual(origin.tmdbID, 456)
    XCTAssertEqual(origin.tmdbType, "tv")
    XCTAssertEqual(origin.tmdbSeason, 3)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertTrue(origin.canUseSourceSeason(3))
    XCTAssertFalse(origin.canUseSourceSeason(2))
  }

  /// 卡片类型是 tv / 剧集 / 带空白时，后台季确认的判断要和归一化后的 TMDB 类型一致。
  func testRouteOriginNormalizesTypeAliasesForSeasonConfirmation() {
    for type in ["tv", "电视剧", "剧集", " 电视剧 "] {
      let item = MediaInfo(
        douban_id: "123", source: "douban", title: "测试剧", type: type, season: 2)
      let origin = MediaActionHandler.routeOrigin(for: item, tmdbId: 456)
      XCTAssertEqual(origin?.sourceSeason, 2, type)
      XCTAssertTrue(origin?.needsSeasonConfirmation == true, type)
    }

    let movie = MediaInfo(
      douban_id: "123", source: "douban", title: "测试电影", type: "电影", season: -1)
    let movieOrigin = MediaActionHandler.routeOrigin(for: movie, tmdbId: 456)
    XCTAssertNil(movieOrigin?.sourceSeason, "电影不应带来源季")
    XCTAssertFalse(movieOrigin?.needsSeasonConfirmation == true, "电影不做后台季确认")
  }

  /// 完整详情和卡片类型写法不同（电视剧 / tv）时仍要保留卡片季，不能因此丢掉分季证据。
  func testMappingMediaKeepsCardSeasonAcrossTypeAliases() {
    let detail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let card = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "tv", season: 2)

    XCTAssertEqual(MediaActionHandler.routeSourceSeason(for: detail, card: card), 2)
    XCTAssertEqual(MediaActionHandler.mappingMedia(for: detail, card: card).season, 2)
  }

  /// 无法归一成 movie / tv 的两个类型不能因为 nil == nil 被当成同类型。
  func testMappingMediaDoesNotKeepCardSeasonForUnknownTypes() {
    let detail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试", type: "音乐")
    let card = MediaInfo(
      douban_id: "123", source: "douban", title: "测试", type: "合集", season: 2)

    XCTAssertNil(MediaActionHandler.routeSourceSeason(for: detail, card: card))
    XCTAssertEqual(MediaActionHandler.mappingMedia(for: detail, card: card).type, "音乐")
  }

  /// 卡片类型带首尾空白时，映射请求仍要按归一化后的 tv 发出，不能退回名称识别。
  func testMappingRequestAcceptsWhitespaceTVType() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: " 电视剧 ", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)
    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertEqual(origin.tmdbSeason, 3)
  }

  /// 详情带负季号是脏数据：应继承卡片里的有效季，否则来源季会变成 nil 并被当成第 1 季可用。
  func testNegativeDetailSeasonInheritsValidCardSeason() {
    let detail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: -1)
    let card = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)

    XCTAssertEqual(MediaActionHandler.routeSourceSeason(for: detail, card: card), 2)
    XCTAssertEqual(MediaActionHandler.mappingMedia(for: detail, card: card).season, 2)

    let inheritedSeason = MediaActionHandler.routeSourceSeason(for: detail, card: card)
    let origin = MediaActionHandler.routeOrigin(
      for: detail, tmdbId: 456, sourceSeason: inheritedSeason)
    XCTAssertEqual(origin?.sourceSeason, 2)
    XCTAssertTrue(origin?.needsSeasonConfirmation == true)
    XCTAssertFalse(origin?.canUseSourceSeason(1) == true)
  }

  /// 卡片类型是 tv / 剧集 / 带空白时，季确认策略也要按归一化后的 TV 处理。
  func testConfirmedSeasonPolicyTreatsTVTypeAliasesAsTV() {
    for type in ["tv", "剧集", " 电视剧 "] {
      let item = MediaInfo(
        douban_id: "123", source: "douban", title: "测试剧", type: type, season: 2)
      let target = MediaInfo(
        tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧")

      XCTAssertFalse(
        TMDBDetailOpenPolicy.targetKeepsConfirmedSeason(target, for: item),
        "\(type) 带来源季时不能放行未确认季的目标")
    }
  }

  /// 完整详情丢了卡片季时，Hero 兜底映射要用卡片季查询，来源季不能退化成 nil。
  func testGetTMDBJumpTargetUsesCardSeasonForMapping() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":null,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":null}}"#
          .utf8
      )
    )
    let fullDetail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let card = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: fullDetail, mappingMedia: card)

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertFalse(origin.canUseSourceSeason(1))
    XCTAssertFalse(origin.canUseSourceSeason(2))
    XCTAssertFalse(origin.needsSeasonConfirmation, "映射目标已经带着季查过，不再后台确认")
    let queries = await CompatibilityEndpointURLProtocol.stub.matchingQueries(
      suffix: "/media/mapping"
    ).compactMap { $0 }
    XCTAssertTrue(queries.last?.contains("season=2") == true)
  }

  func testWholeSeriesMappingKeepsSourceSeasonWithoutFillingFirstSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":null,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":null}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertNil(origin.tmdbSeason)
    XCTAssertFalse(origin.canUseSourceSeason(1))
    XCTAssertFalse(origin.canUseSourceSeason(2))
  }

  func testActionHandlerNameRecognizedTargetDoesNotCarryRouteOrigin() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertNil(target?.tmdbRouteOrigin)
  }

  func testActionHandlerPluginMappingTargetDoesNotCarryRouteOrigin() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"myplugin","media_id":"x-1","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      mediaid_prefix: "myplugin", media_id: "x-1", title: "插件电影", type: "电影")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertNil(target?.tmdbRouteOrigin)
  }

  /// 卡片没写季、映射回包给了具体来源季：按回包算，第 1 季不能直接用这张卡片。
  func testUnseasonedCardUsesSeasonFromMappingResponse() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdbSeasonHint, 3)
    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertEqual(origin.tmdbSeason, 3)
    XCTAssertFalse(origin.canUseSourceSeason(1))
    XCTAssertTrue(origin.canUseSourceSeason(3))
  }

  /// 回包只给了来源季、没有 TMDB 季：来源季记下来，哪一季都不能直接用。
  func testUnseasonedCardWithSeasonOnlyMappingDoesNotFillFirstSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":null}}"#
          .utf8
      )
    )
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertEqual(origin.sourceSeason, 2)
    XCTAssertNil(origin.tmdbSeason)
    XCTAssertFalse(origin.canUseSourceSeason(1))
    XCTAssertFalse(origin.canUseSourceSeason(2))
  }

  /// 映射回包带负季号时按缺失处理，不能把 -1 带进选季提示或来源季。
  func testMappingTargetDropsNegativeSeasonValues() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":-1,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":-1}}"#
          .utf8))
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: -1)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)
    let origin = try XCTUnwrap(target?.tmdbRouteOrigin)
    XCTAssertNil(target?.tmdbSeasonHint)
    XCTAssertNil(origin.tmdbSeason)
    XCTAssertNil(origin.sourceSeason)
  }

  /// 电影映射永远不带 TMDB 季（上游 schema 本来就拒绝电影带季号）。季号统一由
  /// `confirmedTMDBSeason` 取值后，守住电影目标不带选季提示这条约束。
  func testMovieMappingNeverCarriesTMDBSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    // 违反上游合同的回包：电影类型却带了 tmdb_season。
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","season":null,"tmdb_id":456,"tmdb_type":"movie","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    let resolved = try XCTUnwrap(target)
    XCTAssertEqual(resolved.type, "电影")
    XCTAssertNil(resolved.tmdbSeasonHint, "电影不能带 TMDB 季提示")
    XCTAssertNil(resolved.season, "电影导航目标不能带季号")
    XCTAssertNil(resolved.tmdbRouteOrigin?.tmdbSeason)
  }

  /// 完整详情只描述整剧、映射未命中：按完整详情片名识别，选季提示沿用卡片的季，不挂来源条目。
  func testNameRecognitionFallbackKeepsCardSeasonHint() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    let fullDetail = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let card = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧简称", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(
      for: fullDetail,
      mappingMedia: MediaActionHandler.mappingMedia(for: fullDetail, card: card))

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertEqual(target?.tmdbSeasonHint, 2)
    XCTAssertNil(target?.tmdbRouteOrigin)
  }

  func testActionHandlerCanSkipSharedMappingForSearch() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    let item = MediaInfo(douban_id: "123", source: "douban", type: "电视剧")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(
      for: item,
      notifyWhenUnrecognized: false,
      useSharedMapping: false
    )

    XCTAssertNil(target)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.isEmpty)
  }

  func testActionHandlerTreatsZeroTmdbIdAsMissing() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      tmdb_id: 0, douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertEqual(target?.source, "tmdb")
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testActionHandlerBeforeV329FallsBackToNameRecognitionAfterSharedMiss() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.8")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"))
    XCTAssertTrue(paths.contains("/api/v1/media/search"))
    XCTAssertTrue(paths.contains("/api/v1/media/recognize"))
  }

  func testActionHandlerV329WithoutSharedMappingStillNameRecognizesTitledItem() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(
      for: item,
      notifyWhenUnrecognized: false,
      useSharedMapping: false
    )

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertFalse(paths.contains { $0.hasPrefix("/api/v1/media/mapping") })
    XCTAssertTrue(paths.contains("/api/v1/media/search"))
    XCTAssertTrue(paths.contains("/api/v1/media/recognize"))
  }

  func testFetchMediaMappingMatchIsGatedBeforeV329() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let oldService = APIService.isolatedTestingInstance()
    try configure(oldService, backendVersion: "v3.2.8")
    XCTAssertFalse(oldService.supportsMediaMappingMatch)

    let oldMapping = try await oldService.fetchMediaMappingMatch(
      identity: MediaIdentity(source: "douban", mediaId: "123"),
      type: "电视剧",
      season: 2
    )
    XCTAssertNil(oldMapping)
    let oldPaths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(oldPaths.isEmpty)

    let newService = APIService.isolatedTestingInstance()
    try configure(newService, backendVersion: "v3.2.9")
    XCTAssertTrue(newService.supportsMediaMappingMatch)
  }

  func testFetchMediaMappingMatchPostsContractBodyAndDecodesHit() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )

    let mapping = try await service.fetchMediaMappingMatch(
      identity: MediaIdentity(source: "douban", mediaId: "123"),
      type: "电视剧",
      season: 2
    )

    XCTAssertEqual(mapping?.tmdb_id, 456)
    XCTAssertEqual(mapping?.tmdb_type, "tv")
    XCTAssertEqual(mapping?.tmdb_season, 3)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths, ["/api/v1/media/mapping/match"])
    let methods = await CompatibilityEndpointURLProtocol.stub.requestMethods()
    XCTAssertEqual(methods, ["POST"])

    let bodies = await CompatibilityEndpointURLProtocol.stub.matchingBodies(
      suffix: "/media/mapping/match"
    )
    let body = try XCTUnwrap(bodies.compactMap { $0 }.last)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    XCTAssertEqual(json["media_source"] as? String, "douban")
    XCTAssertEqual(json["media_id"] as? String, "123")
    XCTAssertEqual(json["type"] as? String, "tv")
    XCTAssertEqual(json["season"] as? Int, 2)
  }

  func testFetchMediaMappingMatchTreatsNullAsMissAndCachesIt() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )

    let identity = MediaIdentity(source: "douban", mediaId: "123")
    let first = try await service.fetchMediaMappingMatch(
      identity: identity, type: "电视剧", season: 2)
    let second = try await service.fetchMediaMappingMatch(
      identity: identity, type: "电视剧", season: 2)

    XCTAssertNil(first)
    XCTAssertNil(second)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping/match" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/media/mapping"))
  }

  func testActionHandlerSharedHitDoesNotRunOnDemandMatch() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths, ["/api/v1/media/mapping"])
  }

  func testActionHandlerFallsBackToMatchAfterSharedMiss() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":789,"tmdb_type":"movie"}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 789)
    XCTAssertEqual(target?.type, "电影")
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      paths,
      ["/api/v1/media/mapping", "/api/v1/media/mapping/match"]
    )
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
    let bodies = await CompatibilityEndpointURLProtocol.stub.matchingBodies(
      suffix: "/media/mapping/match"
    )
    let body = try XCTUnwrap(bodies.compactMap { $0 }.last)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: body) as? [String: Any]
    )
    XCTAssertEqual(json["media_source"] as? String, "douban")
    XCTAssertEqual(json["media_id"] as? String, "123")
    XCTAssertEqual(json["type"] as? String, "movie")
    XCTAssertNil(json["season"])
  }

  func testActionHandlerStillMatchesWhenSharedMappingFails() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":false,"message":"mapping failed"}"#.utf8)
    )
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 456)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      paths,
      ["/api/v1/media/mapping", "/api/v1/media/mapping/match"]
    )
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testActionHandlerMatchMissFallsBackToNameRecognition() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    // 豆瓣第 2 季不在 TMDB 默认剧集组时，后端查找返回 null，名称识别仍能找到整剧。
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", year: "2024", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertEqual(target?.season, 2)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths, [
      "/api/v1/media/mapping", "/api/v1/media/mapping/match",
      "/api/v1/media/search", "/api/v1/media/recognize",
    ])
  }

  func testActionHandlerMatchFailureFallsBackToNameRecognition() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", year: "2024")
    let failures: [(Data, Int)] = [
      (Data(#"{"detail":"查找 TMDB 链接失败，请稍后重试"}"#.utf8), 502),
      (Data(#"{"detail":"同时查找的条目过多，请稍后重试"}"#.utf8), 429),
      (Data(#"{"detail":"TMDB 链接查找服务暂不可用"}"#.utf8), 503),
      (Data(#"{"success":false,"message":"match failed"}"#.utf8), 200),
    ]

    for (body, statusCode) in failures {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      try configure(service, backendVersion: "v3.2.9")
      await stub.setMediaMappingMatchResponse(body, statusCode: statusCode)
      let handler = MediaActionHandler(apiService: service)

      let target = await handler.getTMDBJumpTarget(for: item)

      XCTAssertEqual(target?.tmdb_id, 209867, "HTTP \(statusCode)")
      XCTAssertFalse(handler.showTMDBNotFoundAlert, "HTTP \(statusCode)")
      XCTAssertFalse(handler.isRecognizingTmdb, "HTTP \(statusCode)")
      let paths = await stub.requestPaths()
      XCTAssertEqual(paths, [
        "/api/v1/media/mapping", "/api/v1/media/mapping/match",
        "/api/v1/media/search", "/api/v1/media/recognize",
      ], "HTTP \(statusCode)")
    }
  }

  func testActionHandlerMatchEchoMismatchFallsBackToNameRecognition() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"999","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8))
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")

    let target = await MediaActionHandler(apiService: service).getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 209867)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/media/recognize"))
  }

  func testOnlyBuiltInConversionSourcesRunMatch() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    let cases: [(MediaInfo, Bool)] = [
      (MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧"), true),
      (MediaInfo(bangumi_id: 404804, source: "bangumi", title: "测试剧", type: "电视剧"), true),
      (MediaInfo(mediaid_prefix: "anilist", media_id: "154587", title: "测试剧", type: "电视剧"), true),
      (MediaInfo(mediaid_prefix: "bangumi", media_id: "abc", title: "测试剧", type: "电视剧"), false),
      (MediaInfo(mediaid_prefix: "myplugin", media_id: "x-1", title: "测试剧", type: "电视剧"), false),
      (MediaInfo(mediaid_prefix: "imdb", media_id: "tt0111161", title: "测试剧", type: "电视剧"), false),
    ]

    for (item, expectsMatch) in cases {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      try configure(service, backendVersion: "v3.2.9")
      let label = item.identity?.mediaKey ?? "nil"
      XCTAssertEqual(MediaActionHandler.canMatchTMDB(for: item, apiService: service), expectsMatch, label)

      let handler = MediaActionHandler(apiService: service)
      let target = await handler.getTMDBJumpTarget(for: item)

      XCTAssertEqual(target?.tmdb_id, 209867, label)
      XCTAssertFalse(handler.showTMDBNotFoundAlert, label)
      let paths = await stub.requestPaths()
      XCTAssertEqual(paths.contains("/api/v1/media/mapping/match"), expectsMatch, label)
      XCTAssertTrue(paths.contains("/api/v1/media/recognize"), label)
    }
  }

  func testMatchHTTP429UsesNameRecognitionForJumpAndOpenedDetail() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingMatchResponse(
      Data(#"{"detail":"同时查找的条目过多，请稍后重试"}"#.utf8), statusCode: 429)
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", year: "2024")
    let handler = MediaActionHandler(apiService: service)
    let target = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(target?.tmdb_id, 209867)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let jumpPaths = await stub.requestPaths()
    XCTAssertEqual(jumpPaths, [
      "/api/v1/media/mapping", "/api/v1/media/mapping/match",
      "/api/v1/media/search", "/api/v1/media/recognize",
    ])

    let preloadTask = MediaPreloadTask(partialMedia: item, apiService: service)
    preloadTask.start()
    defer { preloadTask.cancel() }
    await waitUntil(timeout: 3) { preloadTask.isTmdbRecognitionFinished }
    XCTAssertTrue(preloadTask.isOpenedDetailTMDBPending)
    XCTAssertNil(preloadTask.tmdbId)
    await preloadTask.matchTMDBForOpenedDetail(item)
    XCTAssertFalse(preloadTask.isOpenedDetailTMDBPending)
    XCTAssertEqual(preloadTask.tmdbTarget?.tmdb_id, target?.tmdb_id)
    XCTAssertEqual(preloadTask.tmdbId, target?.tmdb_id)
  }

  func testActionHandlerMatchFailureIsNotCachedAndRepostsOnRetry() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingMatchResponse(
      Data(#"{"success":false,"message":"match failed"}"#.utf8),
      statusCode: 502
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    let first = await handler.getTMDBJumpTarget(for: item)
    let second = await handler.getTMDBJumpTarget(for: item)

    XCTAssertEqual(first?.tmdb_id, 209867)
    XCTAssertEqual(second?.tmdb_id, 209867)
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    XCTAssertFalse(handler.isRecognizingTmdb)
    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping/match" }.count, 2)
    // 按需查找失败不缓存；名称识别的结论在会话里记住，第二次直接用，不再请求识别。
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/recognize" }.count, 1)
  }

  func testPreloadUsesSharedMappingBeforeNameRecognition() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    await CompatibilityEndpointURLProtocol.stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.7")
    await CompatibilityEndpointURLProtocol.stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      )
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let task = MediaPreloadTask(partialMedia: item, apiService: service)
    task.start()
    defer { task.cancel() }

    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }

    XCTAssertTrue(task.isTmdbRecognitionFinished)
    XCTAssertNil(task.tmdbId)
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 456)
    XCTAssertEqual(task.tmdbTarget?.type, "电视剧")
    XCTAssertEqual(task.tmdbTarget?.season, 3)

    let paths = await CompatibilityEndpointURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/media/mapping" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testCrossTypeMappingDoesNotBecomeSubscriptionOrDeletionIdentity() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    // 电影与电视剧可能有同一个数字 ID。命中这条订阅会指向另一部影片。
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456,"media_source":"themoviedb","media_id":"456"}"#.utf8),
      path: "/api/v1/subscribe/media/456")
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))

    await waitUntil(timeout: 3) { task.isSubscribed != nil }
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 456)
    XCTAssertEqual(task.tmdbTarget?.type, "电视剧")
    XCTAssertEqual(task.isSubscribed, false)
    XCTAssertNil(task.tmdbId)
    XCTAssertFalse(preloader.markSubscribed(for: MediaInfo(tmdb_id: 456, type: "电影")))
    XCTAssertEqual(task.isSubscribed, false)

    let viewModel = MediaDetailViewModel(detail: try XCTUnwrap(task.fullDetail), apiService: service)
    viewModel.preloadTask = task
    let request = viewModel.buildSubscribeRequest()
    XCTAssertNil(request.tmdbid)
    XCTAssertEqual(request.media_source, "douban")
    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(confirmation)
    let paths = await stub.requestPaths()
    let methods = await stub.requestMethods()
    XCTAssertTrue(paths.contains("/api/v1/subscribe/media/123"))
    XCTAssertFalse(paths.contains("/api/v1/subscribe/media/456"))
    XCTAssertFalse(methods.contains("DELETE"))
  }

  func testSharedMovieMappingRestoresSubscriptionAndMenuCancelsByRecordID() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.7")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456,"media_source":"themoviedb","media_id":"456"}"#.utf8),
      path: "/api/v1/subscribe/media/456")
    await stub.setDetailLoadResponse(
      Data(#"{"success":true}"#.utf8), path: "/api/v1/subscribe/902")
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))

    await waitUntil(timeout: 3) { task.isSubscribed == true }
    XCTAssertEqual(task.isSubscribed, true)
    XCTAssertNil(task.tmdbId)
    let viewModel = MediaDetailViewModel(detail: try XCTUnwrap(task.fullDetail), apiService: service)
    viewModel.preloadTask = task
    let request = viewModel.buildSubscribeRequest()
    XCTAssertEqual(request.tmdbid, 456)
    XCTAssertEqual(request.media_source, "douban")
    XCTAssertEqual(request.media_id, "123")

    let menu = SubscriptionHandler(apiService: service)
    menu.handleSubscribe(item, expectedSubscribed: true)
    await waitUntil(timeout: 3) { menu.unsubscribeConfirmationMessage != nil }
    XCTAssertNotNil(menu.unsubscribeConfirmationMessage)
    await stub.setDetailLoadResponse(Data("{}".utf8), path: "/api/v1/subscribe/media/456")
    menu.confirmUnsubscribe()
    await waitUntil(timeout: 3) { task.isSubscribed == false }
    XCTAssertEqual(task.isSubscribed, false)

    let paths = await stub.requestPaths()
    let methods = await stub.requestMethods()
    let queries = await stub.requestQueries()
    XCTAssertEqual(zip(paths, methods).filter { $0.1 == "DELETE" }.map { $0.0 }, [
      "/api/v1/subscribe/902"
    ])
    let mappedLookups = paths.indices.filter { paths[$0] == "/api/v1/subscribe/media/456" }
    XCTAssertFalse(mappedLookups.isEmpty)
    for index in mappedLookups {
      let query = try XCTUnwrap(queries[index]?.removingPercentEncoding)
      XCTAssertTrue(query.contains("mtype=电影"))
      XCTAssertFalse(query.contains("title="))
    }
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"))
  }

  func testHeaderWaitsForSharedMovieMappingAndMappedSubscription() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.7")
    let mappingGate = CompatibilityEndpointAsyncGate()
    let mappedLookupGate = CompatibilityEndpointAsyncGate()
    defer {
      Task {
        await mappingGate.open()
        await mappedLookupGate.open()
      }
    }
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8),
      waitFor: mappingGate)
    let lookupPath = "/api/v1/subscribe/media/456"
    await stub.setDetailLoadResponse(Data("[]".utf8), path: "/api/v1/subscribe")
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456}"#.utf8), path: lookupPath,
      waitFor: mappedLookupGate)
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))
    await waitUntil(timeout: 3) {
      let paths = await stub.requestPaths()
      return task.isDetailReady && paths.contains("/api/v1/media/mapping")
    }

    let viewModel = MediaDetailViewModel(detail: item, apiService: service)
    viewModel.preloadTask = task
    let didRefresh = await MediaDetailView.applyReadyPreloadedDetail(
      from: task, to: viewModel, hasRefreshedSubscription: false)
    XCTAssertTrue(didRefresh)
    XCTAssertEqual(task.isSubscribed, false)
    XCTAssertTrue(
      MediaDetailView.blocksHeaderSubscribe(
        detail: viewModel.detail, isUnsubscribing: false, preloadTask: task), "共享映射还没返回")

    await mappingGate.open()
    await waitUntil(timeout: 3) { await stub.requestPaths().contains(lookupPath) }
    XCTAssertEqual(task.mappedMovieTarget(for: viewModel.detail)?.tmdb_id, 456)
    XCTAssertTrue(
      MediaDetailView.blocksHeaderSubscribe(
        detail: viewModel.detail, isUnsubscribing: false, preloadTask: task), "正按映射编号补查订阅")

    await mappedLookupGate.open()
    await waitUntil(timeout: 3) { task.isSubscribed == true }
    XCTAssertEqual(task.isSubscribed, true)
    XCTAssertFalse(
      MediaDetailView.blocksHeaderSubscribe(
        detail: viewModel.detail, isUnsubscribing: false, preloadTask: task))
  }

  func testHeaderWaitsForOpenedMatchAfterSourceSubscriptionLookupFails() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    defer { Task { await matchGate.open() } }
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    let sourceLookupPath = "/api/v1/subscribe/media/123"
    await stub.setDetailLoadResponse(Data(#"{"id":"bad"}"#.utf8), path: sourceLookupPath)
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8),
      waitFor: matchGate)
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456}"#.utf8), path: "/api/v1/subscribe/media/456")
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))
    await waitUntil(timeout: 3) {
      task.hasFinishedDirectSubscriptionCheck && task.isOpenedDetailTMDBPending
    }
    XCTAssertTrue(task.hasFinishedDirectSubscriptionCheck)
    XCTAssertNil(task.isSubscribed)
    let detail = try XCTUnwrap(task.fullDetail)
    let match = Task { await task.matchTMDBForOpenedDetail(detail) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    await stub.setDetailLoadResponse(Data("{}".utf8), path: sourceLookupPath)

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = task
    var openedSubscribeForm = false
    if !MediaDetailView.blocksHeaderSubscribe(
      detail: detail, isUnsubscribing: false, preloadTask: task)
    {
      await MediaDetailView.performHeaderSubscribeAction(
        isSubscribed: viewModel.isSubscribed,
        refreshSubscribedState: {
          await viewModel.refreshSubscriptionStatus() ? viewModel.isSubscribed : nil
        },
        showUnsubscribeConfirm: { XCTFail("还在查找时不打开确认") },
        startSubscribe: { openedSubscribeForm = true })
    }
    XCTAssertFalse(openedSubscribeForm, "来源查询失败后，映射查找仍可能发现已有订阅")

    await matchGate.open()
    await match.value
    XCTAssertEqual(task.isSubscribed, true)
    XCTAssertFalse(
      MediaDetailView.blocksHeaderSubscribe(detail: detail, isUnsubscribing: false, preloadTask: task))
  }

  func testSameAccountTokenRefreshDuringOpenedMatchUsesNewResultAndEndsSubscriptionPending() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    let account = try XCTUnwrap(service.currentUser)
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8),
      waitFor: matchGate)
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))
    await waitUntil(timeout: 3) { task.isSubscribed != nil }
    let detail = try XCTUnwrap(task.fullDetail)
    let match = Task { await task.matchTMDBForOpenedDetail(detail) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    XCTAssertTrue(task.isDirectSubscriptionStatusPending)

    // 同一页面仍在等待查找。旧请求返回 456，新凭据重读返回 789，只有后者能用于订阅补查。
    XCTAssertEqual(task.isSubscribed, false)
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":789}"#.utf8), path: "/api/v1/subscribe/media/789")
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":789,"tmdb_type":"movie"}}"#
          .utf8))
    service.replaceSessionForTesting(
      baseURL: "https://compatibility-endpoint-tests.local", token: "token-2", currentUser: account)
    await matchGate.open()
    await match.value

    let headers = await stub.authorizationHeaders(for: "/api/v1/media/mapping/match")
    XCTAssertEqual(headers, ["Bearer token", "Bearer token-2"])
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 789)
    XCTAssertEqual(task.isSubscribed, true)
    XCTAssertFalse(task.isDirectSubscriptionStatusPending)
    XCTAssertFalse(
      MediaDetailView.blocksHeaderSubscribe(detail: detail, isUnsubscribing: false, preloadTask: task))
  }

  func testOpenedMovieMatchRefreshesSubscriptionAndHeaderKeepsConfirmedRecordID() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()
    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/123")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8),
      waitFor: matchGate)
    let lookupPath = "/api/v1/subscribe/media/456"
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456}"#.utf8), path: lookupPath)
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))
    await waitUntil(timeout: 3) { task.isSubscribed != nil }
    XCTAssertEqual(task.isSubscribed, false)
    let detail = try XCTUnwrap(task.fullDetail)
    let match = Task { await task.matchTMDBForOpenedDetail(detail) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    XCTAssertEqual(task.isSubscribed, false)
    XCTAssertTrue(task.isDirectSubscriptionStatusPending, "按需查找还没结束：来源编号查到的未订阅不算结论，按钮继续转圈")
    XCTAssertTrue(
      MediaDetailView.blocksHeaderSubscribe(detail: detail, isUnsubscribing: false, preloadTask: task),
      "转圈期间按订阅不打开新建表单")
    await matchGate.open()
    await match.value
    XCTAssertEqual(task.isSubscribed, true)
    XCTAssertFalse(task.isDirectSubscriptionStatusPending)
    XCTAssertFalse(task.isRecheckingMappedSubscription)
    XCTAssertFalse(
      MediaDetailView.blocksHeaderSubscribe(detail: detail, isUnsubscribing: false, preloadTask: task))

    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.preloadTask = task
    await stub.setDetailLoadResponse(
      Data(#"{"id":903,"type":"电视剧","tmdbid":456,"season":2}"#.utf8), path: lookupPath)
    await stub.setDetailLoadResponse(
      Data(#"[{"id":903,"name":"同号剧集","type":"电视剧","tmdbid":456,"season":2}]"#.utf8),
      path: "/api/v1/subscribe")
    let didRefresh = await viewModel.refreshSubscriptionStatus()
    XCTAssertTrue(didRefresh)
    XCTAssertFalse(viewModel.isSubscribed)
    let wrongTypeConfirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(wrongTypeConfirmation)

    await stub.setDetailLoadResponse(
      Data(#"{"id":903,"type":"电影","tmdbid":456,"media_source":"themoviedb","media_id":"789"}"#.utf8),
      path: lookupPath)
    let wrongIdentityConfirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    XCTAssertNil(wrongIdentityConfirmation)

    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"type":"电影","tmdbid":456}"#.utf8), path: lookupPath)
    let resolvedConfirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    let confirmation = try XCTUnwrap(resolvedConfirmation)
    XCTAssertEqual(confirmation.subscriptionID, 902)
    await stub.setDetailLoadResponse(
      Data(#"{"id":904,"type":"电影","tmdbid":456}"#.utf8), path: lookupPath)
    await stub.setDetailLoadResponse(
      Data(#"{"success":true}"#.utf8), path: "/api/v1/subscribe/902")
    let didCancel = await viewModel.cancelSubscription(confirmation: confirmation)
    XCTAssertTrue(didCancel)
    XCTAssertTrue(viewModel.isSubscribed)
    let paths = await stub.requestPaths()
    let methods = await stub.requestMethods()
    XCTAssertEqual(zip(paths, methods).filter { $0.1 == "DELETE" }.map { $0.0 }, [
      "/api/v1/subscribe/902"
    ])
  }

  func testMappedTMDBSeasonSurvivesWholeSeriesDetailAndWarmsThatSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    await stub.setDetailLoadResponse(
      Data(
        #"{"tmdb_id":456,"source":"themoviedb","title":"整剧详情","type":"电视剧","season_info":[{"season_number":1},{"season_number":3}]}"#
          .utf8),
      path: "/api/v1/media/456")
    await stub.setDetailLoadResponse(Data("[]".utf8), path: "/api/v1/tmdb/456/3")
    let jumpTarget = await MediaActionHandler(apiService: service).getTMDBJumpTarget(for: item)
    let target = try XCTUnwrap(jumpTarget)
    let preloadedTarget = MediaDetailContainerView.tmdbPreloadTarget(
      for: item, fullDetail: item, recognizedTmdbId: nil, jumpTarget: target, isEnabled: true)
    XCTAssertEqual(preloadedTarget?.tmdbSeasonHint, 3)
    XCTAssertEqual(preloadedTarget?.id, target.id)
    let navigation = ImageNavigationCoordinator(apiService: service)
    defer { navigation.retire() }
    let entry = navigation.push(target)
    let task = try XCTUnwrap(navigation.preloadTask(for: entry))
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/tmdb/456/3") }

    let detail = try XCTUnwrap(task.fullDetail)
    XCTAssertNil(detail.season)
    XCTAssertEqual(MediaDetailEpisodeSeasons.navigationSeason(for: detail, routeMedia: target), 3)
    let episodePaths = await stub.requestPaths().filter { $0.hasPrefix("/api/v1/tmdb/456/") }
    XCTAssertEqual(episodePaths, ["/api/v1/tmdb/456/3"])
  }

  func testMappingTargetSeasonPreservesSpecialsAndUnknown() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let detail = MediaInfo(tmdb_id: 456, type: "电视剧")

    for season in [0, nil] as [Int?] {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      try configure(service, backendVersion: "v3.2.9")
      let jsonSeason = season.map(String.init) ?? "null"
      await stub.setMediaMappingResponse(
        Data("""
          {"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":\(jsonSeason)}}
          """.utf8))
      let jumpTarget = await MediaActionHandler(apiService: service).getTMDBJumpTarget(for: item)
      let target = try XCTUnwrap(jumpTarget)
      XCTAssertEqual(target.season, season)
      XCTAssertEqual(MediaDetailEpisodeSeasons.navigationSeason(for: detail, routeMedia: target), season)
    }
  }

  /// 名称识别路径也不能把负季号写进选季提示。
  func testRecognizedTargetDropsNegativeSeasonHint() {
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: -1)

    let resolution = MediaActionHandler.recognizedTMDBTarget(
      for: item, tmdbId: 456)

    XCTAssertNil(resolution?.target.season)
    XCTAssertNil(resolution?.target.tmdbSeasonHint)
  }

  func testFocusPreloadDefersMatchUntilOpeningDetailAndSeasonsDoNotWaitForMatch() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setDetailLoadResponse(
      Data(
        #"{"douban_id":"123","source":"douban","title":"测试剧","type":"电视剧","season_info":[{"season_number":2,"episode_count":12}]}"#
          .utf8
      ),
      path: "/api/v1/media/123"
    )
    await stub.setDetailLoadResponse(Data("[]".utf8), path: "/api/v1/mediaserver/notexists")
    await stub.setDetailLoadResponse(Data("[]".utf8), path: "/api/v1/subscribe/")
    await stub.setMediaMappingResponse(
      Data(#"{"success":true,"data":null}"#.utf8)
    )
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8
      ),
      waitFor: matchGate
    )
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let navigation = ImageNavigationCoordinator(apiService: service)
    navigation.setStackForeground(true)
    defer { navigation.retire() }
    let task = try XCTUnwrap(
      service.mediaPreloader.preloadFocusedCandidateIfNeeded(for: item, stackID: navigation.id)
    )

    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished && task.fullDetail != nil }
    XCTAssertTrue(task.isTmdbRecognitionFinished)
    XCTAssertTrue(task.isOpenedDetailTMDBPending)
    XCTAssertNil(task.tmdbTarget)
    let warmedPaths = await stub.requestPaths()
    XCTAssertEqual(warmedPaths.filter { $0.hasPrefix("/api/v1/media/mapping") }, [
      "/api/v1/media/mapping"
    ])

    let entry = navigation.push(item)
    XCTAssertTrue(navigation.preloadTask(for: entry) === task)
    let detail = try XCTUnwrap(task.fullDetail)
    let match = Task { await task.matchTMDBForOpenedDetail(detail) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    let pendingPaths = await stub.requestPaths()
    XCTAssertTrue(pendingPaths.contains("/api/v1/media/mapping/match"))

    await waitUntil(timeout: 3) { task.isDetailReady && task.isSeasonDataLoaded }
    XCTAssertTrue(task.isDetailReady)
    XCTAssertTrue(task.isSeasonDataLoaded)
    XCTAssertEqual(task.seasonViewModel?.seasonInfos.compactMap(\.season_number), [2])
    XCTAssertEqual(task.seasonViewModel?.hasSeasonLoadError, false)
    XCTAssertNil(task.tmdbTarget)

    XCTAssertTrue(task.isOpenedDetailTMDBPending)
    await matchGate.open()
    await match.value
    XCTAssertFalse(task.isOpenedDetailTMDBPending)
    XCTAssertNil(task.tmdbId)
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 456)
    XCTAssertEqual(task.tmdbTarget?.type, "电视剧")
    XCTAssertEqual(task.tmdbTarget?.season, 3)

    let paths = await stub.requestPaths()
    let mappingPaths = paths.filter { $0.hasPrefix("/api/v1/media/mapping") }
    XCTAssertEqual(
      mappingPaths,
      ["/api/v1/media/mapping", "/api/v1/media/mapping/match"]
    )
    let matchBody = await stub.requestBody(suffix: "/media/mapping/match")
    let body = try XCTUnwrap(matchBody)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(json["season"] as? Int, 2)
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testOpenedDetailMatchMissNameRecognizesAndReleasesWaitingJump() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"来源电影","type":"电影","year":"2024"}"#.utf8),
      path: "/api/v1/media/123")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(#"{"success":true,"data":null}"#.utf8), waitFor: matchGate)
    await stub.setManualMediaResponse(
      title: "来源电影",
      data: Data(
        #"[{"source":"themoviedb","tmdb_id":209867,"title":"来源电影","type":"电影","year":"2024"}]"#.utf8))
    await stub.setDetailLoadResponse(
      Data(#"{"id":905,"type":"电影","tmdbid":209867}"#.utf8),
      path: "/api/v1/subscribe/media/209867")
    let item = MediaInfo(douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))

    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished && task.isSubscribed != nil }
    XCTAssertTrue(task.isOpenedDetailTMDBPending)
    XCTAssertEqual(task.isSubscribed, false)
    XCTAssertNil(task.tmdbId)
    let preloadPaths = await stub.requestPaths()
    XCTAssertFalse(preloadPaths.contains("/api/v1/media/recognize"))

    let jump = CompatibilityEndpointReleaseFlag()
    let waitingJump = Task {
      await task.waitForTMDBIdentification()
      jump.isReleased = true
    }
    let detail = try XCTUnwrap(task.fullDetail)
    let match = Task { await task.matchTMDBForOpenedDetail(detail) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    XCTAssertFalse(jump.isReleased)

    await matchGate.open()
    await match.value
    await waitingJump.value

    XCTAssertTrue(jump.isReleased)
    XCTAssertFalse(task.isOpenedDetailTMDBPending)
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 209867)
    XCTAssertEqual(task.tmdbTarget?.type, "电影")
    XCTAssertEqual(task.tmdbId, 209867)
    // 名称识别结果只用于跳转，不按猜出的编号补查订阅。
    XCTAssertEqual(task.isSubscribed, false)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/subscribe/media/209867"))
  }

  /// 分季卡片用简称、完整详情给出正式片名：名称识别用正式片名，只从卡片沿用季号。
  func testOpenedDetailRecognitionUsesFullDetailTitleAndKeepsCardSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"123","title":"作品 A：特别篇","type":"电视剧","year":"2024"}"#.utf8),
      path: "/api/v1/media/123")
    await stub.setMediaMappingMatchResponse(Data(#"{"success":true,"data":null}"#.utf8))
    await stub.setManualMediaResponse(
      title: "作品 A",
      data: Data(#"[{"source":"themoviedb","tmdb_id":111,"title":"作品 A","type":"电视剧","year":"2019"}]"#.utf8))
    await stub.setManualMediaResponse(
      title: "作品 A：特别篇",
      data: Data(
        #"[{"source":"themoviedb","tmdb_id":222,"title":"作品 A：特别篇","type":"电视剧","year":"2024"}]"#.utf8))
    let item = MediaInfo(douban_id: "123", source: "douban", title: "作品 A", type: "电视剧", season: 2)
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))

    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished && task.fullDetail != nil }
    XCTAssertTrue(task.isOpenedDetailTMDBPending)
    let detail = try XCTUnwrap(task.fullDetail)
    XCTAssertNil(detail.season)
    await task.matchTMDBForOpenedDetail(detail)

    XCTAssertFalse(task.isOpenedDetailTMDBPending)
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 222)
    XCTAssertEqual(task.tmdbTarget?.tmdbSeasonHint, 2)
    // 卡片用卡片季号查映射，识别不再用卡片简称。
    let matchBody = await stub.requestBody(suffix: "/media/mapping/match")
    let body = try XCTUnwrap(matchBody)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(json["season"] as? Int, 2)
  }

  func testCancelledOpenedDetailMatchStaysPendingAndRerunsWhenShownAgain() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8),
      waitFor: matchGate)
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let task = MediaPreloadTask(partialMedia: item, apiService: service)
    task.start()
    defer { task.cancel() }
    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }
    XCTAssertTrue(task.isOpenedDetailTMDBPending)

    let firstMatch = Task { await task.matchTMDBForOpenedDetail(item) }
    await waitUntil(timeout: 3) { await stub.requestPaths().contains("/api/v1/media/mapping/match") }
    firstMatch.cancel()
    await firstMatch.value
    XCTAssertTrue(task.isOpenedDetailTMDBPending)
    XCTAssertNil(task.tmdbTarget)
    XCTAssertNil(task.tmdbId)

    await matchGate.open()
    await task.matchTMDBForOpenedDetail(item)
    XCTAssertFalse(task.isOpenedDetailTMDBPending)
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 456)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  func testPluginSourcePreloadNeverNameRecognizesButJumpDoes() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    // 主来源是插件、但带着豆瓣 ID 的条目会显示 TMDB 按钮。
    let item = MediaInfo(
      douban_id: "123", mediaid_prefix: "myplugin", media_id: "x-1", title: "测试剧", type: "电视剧")
    XCTAssertTrue(item.canJumpToTMDB)

    for version in ["v3.2.8", "v3.2.9"] {
      await stub.reset()
      let service = APIService.isolatedTestingInstance()
      try configure(service, backendVersion: version)
      let task = MediaPreloadTask(partialMedia: item, apiService: service)
      task.start()
      await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }
      await task.matchTMDBForOpenedDetail(item)

      XCTAssertTrue(task.isTmdbRecognitionFinished, version)
      XCTAssertFalse(task.isOpenedDetailTMDBPending, version)
      XCTAssertNil(task.tmdbId, version)
      XCTAssertNil(task.tmdbTarget, version)
      let preloadPaths = await stub.requestPaths()
      XCTAssertFalse(preloadPaths.contains("/api/v1/media/search"), version)
      XCTAssertFalse(preloadPaths.contains("/api/v1/media/recognize"), version)
      XCTAssertFalse(preloadPaths.contains("/api/v1/media/mapping/match"), version)
      task.cancel()

      // 用户按下 TMDB 时才按名称识别。
      let target = await MediaActionHandler(apiService: service).getTMDBJumpTarget(for: item)
      XCTAssertEqual(target?.tmdb_id, 209867, version)
      let jumpPaths = await stub.requestPaths()
      XCTAssertTrue(jumpPaths.contains("/api/v1/media/recognize"), version)
      XCTAssertFalse(jumpPaths.contains("/api/v1/media/mapping/match"), version)
    }
  }

  func testOldBackendPreloadStillNameRecognizesBuiltInSourceAndKeepsCardSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.8")
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let task = MediaPreloadTask(partialMedia: item, apiService: service)
    task.start()
    defer { task.cancel() }
    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }

    XCTAssertFalse(task.isOpenedDetailTMDBPending)
    XCTAssertEqual(task.tmdbId, 209867)
    let target = try XCTUnwrap(task.tmdbTarget)
    XCTAssertEqual(target.tmdb_id, 209867)
    XCTAssertEqual(target.type, "电视剧")
    XCTAssertEqual(target.tmdbSeasonHint, 2)
    // 目标页只有整剧详情时仍按分季卡片的季号选季；没有这一季时由选季逻辑回到默认季。
    let wholeSeries = MediaInfo(tmdb_id: 209867, type: "电视剧")
    XCTAssertEqual(MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: target), 2)
    XCTAssertEqual(MediaDetailEpisodeSeasons.current(selected: 2, preferred: nil, available: [1]), 1)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"))
  }

  func testOldBackendUnmatchedRecognitionIsRecordedForWaitingJump() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.8")
    // 识别桩只给出剧集，电影类型不匹配，识别确认没有结果。
    let item = MediaInfo(douban_id: "123", source: "douban", title: "未知电影", type: "电影")
    let task = MediaPreloadTask(partialMedia: item, apiService: service)
    task.start()
    defer { task.cancel() }
    await waitUntil(timeout: 3) { task.isTmdbRecognitionFinished }

    XCTAssertTrue(task.isTMDBUnrecognized(for: item))
    // 完整详情换了正式片名时，卡片的结论不适用，按钮还要再识别一次。
    let fullDetail = MediaInfo(douban_id: "123", source: "douban", title: "未知电影 导演剪辑版", type: "电影")
    XCTAssertFalse(task.isTMDBUnrecognized(for: fullDetail))
    let otherYear = MediaInfo(douban_id: "123", source: "douban", title: "未知电影", type: "电影", year: "2020")
    XCTAssertFalse(task.isTMDBUnrecognized(for: otherYear))
    XCTAssertNil(task.tmdbId)
    XCTAssertNil(task.tmdbTarget)
  }

  func testLiveRecognitionJumpKeepsSeasonCardHint() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.8")
    let item = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let handler = MediaActionHandler(apiService: service)

    // 预载还没结果时长按「TMDB详情页」：实时识别的目标与预载结果一样带选季提示。
    let liveTarget = await handler.getTMDBJumpTarget(for: item)
    let live = try XCTUnwrap(liveTarget)
    XCTAssertEqual(live.tmdb_id, 209867)
    XCTAssertEqual(live.season, 2)
    XCTAssertEqual(live.tmdbSeasonHint, 2)
    let wholeSeries = MediaInfo(tmdb_id: 209867, type: "电视剧")
    XCTAssertEqual(MediaDetailEpisodeSeasons.navigationSeason(for: wholeSeries, routeMedia: live), 2)

    // 传入预载识别出的编号时同样带上。
    let preloaded = await handler.getTMDBJumpTarget(for: item, targetTmdbId: 209867)
    XCTAssertEqual(preloaded?.tmdbSeasonHint, 2)
  }

  /// 名称识别可能猜中同名同年的另一部：猜出的编号只用于 TMDB 跳转，
  /// 不决定原影片的订阅状态，也不进入新建或取消订阅。
  func testRecognizedMovieIDStaysOutOfSubscriptionChain() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.8")
    await stub.setDetailLoadResponse(
      Data(#"{"source":"douban","douban_id":"27601044","title":"小美人鱼","type":"电影","year":"2023"}"#.utf8),
      path: "/api/v1/media/27601044")
    await stub.setManualMediaResponse(
      title: "小美人鱼",
      data: Data(
        #"[{"source":"themoviedb","tmdb_id":1136767,"title":"小美人鱼","type":"电影","year":"2023"}]"#.utf8))
    // 猜中的另一部已有订阅，原影片自己没有。
    await stub.setDetailLoadResponse(
      Data(#"{"id":902,"name":"小美人鱼","year":"2023","type":"电影","tmdbid":1136767}"#.utf8),
      path: "/api/v1/subscribe/media/1136767")
    let item = MediaInfo(douban_id: "27601044", source: "douban", title: "小美人鱼", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let task = try XCTUnwrap(preloader.acquireNavigation(for: item, owner: UUID()))

    await waitUntil(timeout: 3) { task.isSubscribed != nil }
    XCTAssertEqual(task.tmdbTarget?.tmdb_id, 1136767)
    XCTAssertEqual(task.isSubscribed, false)

    let viewModel = MediaDetailViewModel(detail: try XCTUnwrap(task.fullDetail), apiService: service)
    viewModel.preloadTask = task
    XCTAssertNil(viewModel.buildSubscribeRequest().tmdbid)
    let didRefresh = await viewModel.refreshSubscriptionStatus()
    XCTAssertTrue(didRefresh)
    XCTAssertEqual(task.isSubscribed, false)

    let menu = SubscriptionHandler(apiService: service)
    menu.handleSubscribe(item, expectedSubscribed: false)
    await waitUntil(timeout: 3) { menu.editorRequest != nil || !menu.notificationMessage.isEmpty }
    XCTAssertEqual(menu.notificationMessage, "")
    XCTAssertNil(menu.editorRequest?.subscribe.tmdbid)
    XCTAssertEqual(menu.editorRequest?.subscribe.doubanid, "27601044")
    XCTAssertEqual(task.isSubscribed, false)

    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/subscribe/media/1136767"))
    let methods = await stub.requestMethods()
    XCTAssertFalse(methods.contains("DELETE"))
  }

  /// 默认详情入口：映射命中时直接打开 TMDB 详情页，原来源身份不进入跳转目标；
  /// 映射端点只要求已登录用户，没有 search 权限也能打开。
  func testDefaultDetailOpenUsesMappedTMDBTarget() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    XCTAssertEqual(coordinator.topEntryID, entry.id)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertEqual(target.type, "电影")
    XCTAssertEqual(target.source, "tmdb")
    XCTAssertNil(target.douban_id)
    XCTAssertEqual(coordinator.detailTarget(forEntryID: entry.id)?.tmdb_id, 456)
    let paths = await stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/media/mapping"))
    XCTAssertFalse(paths.contains("/api/v1/media/search"))
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  /// 映射和按需查找都没有结果时，正常打开原来源详情页；名称识别桩会命中另一部作品，默认入口不得使用它。
  func testDefaultDetailOpenFallsBackWhenBackendFindsNothing() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(apiService: service)

    let opened = await handler.openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdb_id)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))
    XCTAssertFalse(handler.showTMDBNotFoundAlert)
    let paths = await stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/media/mapping/match"))
    XCTAssertFalse(paths.contains("/api/v1/media/search"))
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  /// 识别超过等待上限时不再等，直接打开原来源详情页。
  func testDefaultDetailOpenFallsBackAfterRecognitionTimeout() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8),
      waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }
    let handler = MediaActionHandler(
      apiService: service, openRecognitionTimeout: .milliseconds(60))

    let started = ContinuousClock.now
    let opened = await handler.openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let elapsed = ContinuousClock.now - started
    defer { Task { await matchGate.open() } }

    XCTAssertLessThan(elapsed, .seconds(2), "按下后必须立即入栈，不能等识别")
    let settledTarget = await waitForDetailSettled(coordinator, entry: entry)
    var target = try XCTUnwrap(settledTarget)
    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdb_id)
    // 迟到结果不能再改页：放行后即使后端给出目标，也必须停在来源页。
    await matchGate.open()
    try? await Task.sleep(for: .milliseconds(200))
    target = try XCTUnwrap(coordinator.detailTarget(forEntryID: entry.id))
    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdb_id)
  }

  /// 后端只有共享映射、没有按需识别/上报 API（v3.2.8）时默认跳转整体不启用，
  /// 直接打开原来源页，不退回名称识别去直查 TMDB。
  func testDefaultDetailOpenRequiresRecognitionReportingCapability() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.8")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    // 不带标题：源页预载即使启动也不会走名称识别，便于断言这次打开没有识别请求。
    let item = MediaInfo(douban_id: "123", source: "douban", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let started = ContinuousClock.now
    let entry = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let elapsed = ContinuousClock.now - started
    let route = try XCTUnwrap(entry?.route)
    guard case .media(let target) = route else { return XCTFail("应打开原来源详情页") }

    XCTAssertLessThan(elapsed, .milliseconds(500))
    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdb_id)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"))
    XCTAssertFalse(paths.contains("/api/v1/media/search"))
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"))
  }

  /// TMDB 主身份的剧集卡片原样入栈，剧集行按它自带的季号选季；
  /// 与默认打开开关和后端版本无关，同一张卡片打开后总停在同一季，完整详情不带季号也一样。
  func testTMDBPrimarySeasonSelectionIgnoresDefaultOpenSettingAndBackendVersion() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }

    let cases: [(enabled: Bool, backendVersion: String)] = [
      (true, "v3.2.9"), (false, "v3.2.9"), (true, "v3.2.8"),
    ]
    for (enabled, backendVersion) in cases {
      await CompatibilityEndpointURLProtocol.stub.reset()
      let service = APIService.isolatedTestingInstance()
      try configure(service, backendVersion: backendVersion)
      let restoreSetting = overrideDefaultOpenTMDBDetail(enabled)
      defer { restoreSetting() }
      let item = MediaInfo(
        tmdb_id: 456, source: "themoviedb", title: "测试剧", type: "电视剧", season: 2)
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      defer { coordinator.retire() }

      let entry = await MediaActionHandler(apiService: service).openMediaDetail(
        item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
      let label = "开关 \(enabled)，后端 \(backendVersion)"
      let route = try XCTUnwrap(entry?.route, label)
      guard case .media(let target) = route else { return XCTFail("应打开 TMDB 详情页：\(label)") }

      XCTAssertEqual(target.tmdb_id, 456, label)
      XCTAssertEqual(target.season, 2, label)
      let fullDetail = MediaInfo(tmdb_id: 456, source: "themoviedb", type: "电视剧")
      XCTAssertEqual(
        MediaDetailEpisodeSeasons.navigationSeason(for: fullDetail, routeMedia: target), 2, label)
    }
  }

  /// 电影精确订阅查询只看媒体身份：没有映射（目标就是自身）时不重复请求同一地址。
  func testExactMovieSubscriptionLookupSkipsDuplicateIdentity() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    let lookupPath = "/api/v1/subscribe/media/456"
    await stub.setDetailLoadResponse(Data("{}".utf8), path: lookupPath)
    let movie = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "电影", type: "电影")

    let selfLookup = try await service.fetchExactMovieSubscription(for: movie, mappedTo: movie)
    XCTAssertNil(selfLookup)
    var paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == lookupPath }.count, 1, "同一身份只查一次")

    await stub.reset()
    await stub.setDetailLoadResponse(Data("{}".utf8), path: lookupPath)
    await stub.setDetailLoadResponse(Data("{}".utf8), path: "/api/v1/subscribe/media/123")
    let source = MediaInfo(douban_id: "123", source: "douban", title: "电影", type: "电影")
    let mappedLookup = try await service.fetchExactMovieSubscription(for: source, mappedTo: movie)
    XCTAssertNil(mappedLookup)
    paths = await stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/subscribe/media/123"), "映射时仍先查原来源")
    XCTAssertTrue(paths.contains(lookupPath), "原来源没有时再查目标")
  }

  /// 非 TMDB 主来源带辅助 TMDB ID 和季号时，只有映射确认的 TMDB 季才交给剧集行。
  func testDefaultDetailOpenUsesConfirmedTMDBSeasonForAuxiliaryID() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":3}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertEqual(target.tmdbSeasonHint, 3)
    XCTAssertEqual(
      MediaDetailEpisodeSeasons.navigationSeason(for: target, routeMedia: target), 3)
  }

  /// 电影条目带 season 0 时，API 会归一化为 nil；客户端不能要求映射回显 0。
  func testMovieSeasonZeroUsesNormalizedMappingSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影", season: 0)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertEqual(target.type, "电影")
  }

  /// 辅助 TMDB ID 的来源季号确认不到时回原来源页，不把来源季号当成 TMDB 季。
  func testDefaultDetailOpenFallsBackWhenAuxiliarySeasonIsUnconfirmed() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdbSeasonHint)
  }

  /// 映射确认了 TMDB 关系但没给季号时，仍回原来源页，不把卡片季号当成 TMDB 季。
  func testDefaultDetailOpenFallsBackWhenAuxiliaryMappingHasNoSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdbSeasonHint)
  }

  /// 没有辅助 TMDB ID 的分季条目也只在映射确认 TMDB 季后才打开 TMDB。
  func testDefaultDetailOpenFallsBackWhenMappingSeasonIsUnconfirmed() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    XCTAssertEqual(target.apiMediaId, item.apiMediaId)
    XCTAssertNil(target.tmdbSeasonHint)
  }

  /// 映射没有回显请求的来源季时，即使给了 TMDB 季也不能拿来给分季卡片选季。
  func testDefaultDetailOpenRejectsMappingWithoutRequestedSourceSeason() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)
    let payloads = [
      #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv","tmdb_season":1}}"#,
      #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":1,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":1}}"#,
    ]

    for payload in payloads {
      await stub.reset()
      await stub.setMediaMappingResponse(Data(payload.utf8))
      // 每个反例独立会话，避免上一轮映射命中写进会话缓存，第二轮读到旧响应。
      let service = APIService.isolatedTestingInstance()
      try configureSearcher(service, backendVersion: "v3.2.9")
      let restoreSetting = overrideDefaultOpenTMDBDetail(true)
      defer { restoreSetting() }
      let coordinator = ImageNavigationCoordinator(apiService: service)
      coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
      let opened = await MediaActionHandler(apiService: service).openMediaDetail(
        item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: nil)
      let entry = try XCTUnwrap(opened)
      let settled = await waitForDetailSettled(coordinator, entry: entry)
      let target = try XCTUnwrap(settled)
      XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))
      coordinator.retire()

      let paths = await stub.requestPaths()
      XCTAssertTrue(paths.contains("/api/v1/media/mapping"))
      XCTAssertFalse(paths.contains("/api/v1/media/456"))
      XCTAssertEqual(target.apiMediaId, item.apiMediaId)
      XCTAssertNil(target.tmdbSeasonHint)
    }
  }

  /// 分季卡片拿到整剧关系（回显季号为空）时，预载和手动跳转仍用后端给的 TMDB 编号，
  /// 只是不带选季提示；不退回按需查找和名称识别。回显另一季的关系仍整条不用。
  func testSeasonCardKeepsWholeSeriesMappingWithoutSeasonHint() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    let item = MediaInfo(
      douban_id: "123", source: "douban", media_id: "123",
      title: "测试剧", type: "电视剧", season: 2)

    await stub.reset()
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv","tmdb_season":1}}"#
          .utf8))
    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")

    let preloaded = try await MediaActionHandler.sharedTMDBTarget(for: item, apiService: service)
    XCTAssertEqual(preloaded?.target.tmdb_id, 456, "预载仍用整剧关系的 TMDB 编号")
    XCTAssertNil(preloaded?.target.tmdbSeasonHint, "没确认来源季，不替分季卡片选季")
    XCTAssertEqual(preloaded?.isNameRecognized, false)

    let jumped = await MediaActionHandler(apiService: service).getTMDBJumpTarget(for: item)
    XCTAssertEqual(jumped?.tmdb_id, 456, "手动跳转仍用整剧关系的 TMDB 编号")
    XCTAssertNil(jumped?.tmdbSeasonHint)
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/mapping/match"), "已有关系，不再按需查找")
    XCTAssertFalse(paths.contains("/api/v1/media/recognize"), "已有关系，不退回名称识别")

    await stub.reset()
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":1,"tmdb_id":456,"tmdb_type":"tv","tmdb_season":1}}"#
          .utf8))
    let otherSeasonService = APIService.isolatedTestingInstance()
    try configureSearcher(otherSeasonService, backendVersion: "v3.2.9")
    let otherSeason = try await MediaActionHandler.sharedTMDBTarget(
      for: item, apiService: otherSeasonService)
    XCTAssertNil(otherSeason, "回显了另一季，是别的季的关系")
  }

  /// 同一来源页面连续两次按下只入栈一次：第一次立即入栈后 token 失效，第二次被丢弃。
  func testSecondPressOnSamePagePushesOnlyOnce() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let itemA = MediaInfo(
      tmdb_id: 111, douban_id: "111", source: "douban", media_id: "111",
      title: "A", type: "电影")
    let itemB = MediaInfo(
      tmdb_id: 222, douban_id: "222", source: "douban", media_id: "222",
      title: "B", type: "电影")
    let handler = MediaActionHandler(apiService: service)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let firstToken = coordinator.sourceToken()
    let secondToken = coordinator.sourceToken()
    let firstOpened = await handler.openMediaDetail(
      itemA, in: coordinator, sourceToken: firstToken)
    let firstEntry = try XCTUnwrap(firstOpened)
    let secondEntry = await handler.openMediaDetail(
      itemB, in: coordinator, sourceToken: secondToken)

    XCTAssertNil(secondEntry)
    XCTAssertEqual(coordinator.topEntryID, firstEntry.id)
    guard case .media(let target) = firstEntry.route else { return XCTFail("第一次按下应打开 A") }
    XCTAssertEqual(target.tmdb_id, 111)
  }

  /// 一个导航栈的慢识别不能吞掉另一个栈的详情点击；慢栈离页后取消，不把结果落到新页面。
  func testDefaultDetailOpenOnAnotherStackIsNotBlockedBySlowRecognition() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(nil, waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let slowItem = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let fastItem = MediaInfo(
      tmdb_id: 999, douban_id: "999", source: "douban", media_id: "999",
      title: "测试电影", type: "电影")
    let coordinatorA = ImageNavigationCoordinator(apiService: service)
    let coordinatorB = ImageNavigationCoordinator(apiService: service)
    coordinatorA.setStackPresentation(isSelected: true, scenePhase: .active)
    coordinatorB.setStackPresentation(isSelected: true, scenePhase: .active)
    defer {
      coordinatorA.retire()
      coordinatorB.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let slowOpened = await handler.openMediaDetail(
      slowItem, in: coordinatorA, sourceToken: coordinatorA.sourceToken())
    let slowEntry = try XCTUnwrap(slowOpened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(coordinatorA.isResolvingDetailTarget(entryID: slowEntry.id))
    let started = ContinuousClock.now
    let opened = await handler.openMediaDetail(
      fastItem, in: coordinatorB, sourceToken: coordinatorB.sourceToken())
    let entry = try XCTUnwrap(opened)
    let elapsed = ContinuousClock.now - started

    XCTAssertLessThan(elapsed, .seconds(1))
    XCTAssertFalse(coordinatorB.isResolvingDetailTarget(entryID: entry.id))
    guard case .media(let target) = entry.route else { return XCTFail("应打开 TMDB 详情页") }
    XCTAssertEqual(target.tmdb_id, 999)

    coordinatorA.retire()
    await matchGate.open()
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(coordinatorA.detailTarget(forEntryID: slowEntry.id))
  }

  /// 来源导航栈离开时立即结束待确认，不把结果留到新页面。
  func testDefaultDetailOpenStopsWaitingWhenSourceLeaves() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(nil, waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer {
      coordinator.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let opened = await handler.openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(coordinator.isResolvingDetailTarget(entryID: entry.id))
    let started = ContinuousClock.now
    coordinator.retire()
    _ = await matchGate.open()
    try? await Task.sleep(for: .milliseconds(100))
    let elapsed = ContinuousClock.now - started

    XCTAssertLessThan(elapsed, .seconds(1))
    XCTAssertNil(coordinator.topEntryID)
    XCTAssertNil(coordinator.detailTarget(forEntryID: entry.id))
  }

  /// 映射已经确认，剩下的是当前页面的焦点交接。同账号换票不打断这次换页。
  func testSameAccountTokenRefreshDuringHandoffCommitsConfirmedTarget() async throws {
    try await checkDetailHandoffDuringAccountUpdate(switchingUser: false)
  }

  /// 换账号后即使旧页面的焦点回调迟到，也不能再切到原账号确认的目标。
  func testAccountChangeDuringHandoffDoesNotCommitTarget() async throws {
    try await checkDetailHandoffDuringAccountUpdate(switchingUser: true)
  }

  private func checkDetailHandoffDuringAccountUpdate(switchingUser: Bool) async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let coordinator = ImageNavigationCoordinator(
      apiService: service, detailHandoffHostFocusFallback: .seconds(10))
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      coordinator.isHandingOffDetailTarget(entryID: entry.id)
    }
    XCTAssertTrue(coordinator.isHandingOffDetailTarget(entryID: entry.id))
    // 映射已返回，焦点宿主还没获焦，此时仍显示来源页。
    XCTAssertEqual(coordinator.detailTarget(for: entry)?.id, item.id)

    let previous = service.session
    let refreshed = Token(
      access_token: "refreshed-token", token_type: "bearer",
      super_user: FlexibleBool(false), permissions: ["discovery": true, "subscribe": true],
      user_id: switchingUser ? 43 : 42, user_name: switchingUser ? "other" : "subscriber", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "https://compatibility-endpoint-tests.local",
      token: refreshed.access_token,
      currentUser: refreshed)
    XCTAssertNotEqual(service.session.credentialID, previous.credentialID)
    XCTAssertEqual(service.session.instanceID == previous.instanceID, !switchingUser)

    coordinator.detailTargetHandoffHostDidFocus(entryID: entry.id)
    let target = try XCTUnwrap(coordinator.detailTarget(for: entry))
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))
    if switchingUser {
      XCTAssertEqual(target.id, item.id)
      XCTAssertNil(target.tmdb_id)
    } else {
      XCTAssertEqual(coordinator.topEntryID, entry.id)
      XCTAssertEqual(target.source, "tmdb")
      XCTAssertEqual(target.tmdb_id, 456)
      XCTAssertTrue(coordinator.isHandingOffDetailTarget(entryID: entry.id))
      coordinator.detailTargetHandoffDidFocus(entryID: entry.id, pageMediaID: target.id)
    }
    XCTAssertFalse(coordinator.isHandingOffDetailTarget(entryID: entry.id))
  }

  /// 真实深链入口接管：来源 Tab 的确认还没返回时，ContentViewModel 收到 Top Shelf 深链。
  /// 旧查找迟到返回有效目标也不能改来源页；新栈的详情属于深链入口。
  func testTopShelfDeepLinkEntryTakesOverPendingConfirmOnAnotherTab() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "token", token_type: "bearer",
      super_user: FlexibleBool(false), permissions: ["discovery": true],
      user_id: 44, user_name: "shelf", avatar: nil)
    try configure(service, backendVersion: "v3.2.9", currentUser: user)
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8),
      waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let slowItem = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let model = ContentViewModel(
      manager: service.fixtureManager,
      compatibilityRegistry: BackendCompatibilityTestFixtures.registry())
    model.isPreparingStartupSession = false
    model.selectedTab = .home
    model.recommendNavigation.setStackPresentation(isSelected: true, scenePhase: .active)

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      slowItem,
      in: model.recommendNavigation,
      sourceToken: model.recommendNavigation.sourceToken())
    let slowEntry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(model.recommendNavigation.isResolvingDetailTarget(entryID: slowEntry.id))

    let payload = TopShelfRoutePayload(
      entryOrigin: .explore,
      source: "themoviedb",
      mediaID: nil,
      mediaIDPrefix: nil,
      tmdbID: 777,
      doubanID: nil,
      bangumiID: nil,
      anilistID: nil,
      imdbID: nil,
      tvdbID: nil,
      title: "主屏条目",
      type: "电影",
      year: "2026",
      season: nil,
      posterPath: nil,
      collectionID: nil)
    let router = TopShelfNavigationRouter(store: nil)
    let opening = model.handleTopShelfURL(
      try TopShelfDeepLink.url(for: payload), router: router)

    XCTAssertEqual(opening, .accepted)
    XCTAssertEqual(model.selectedTab, .explore)
    let shelfEntryID = try XCTUnwrap(model.topShelfRoute?.id)
    XCTAssertEqual(model.exploreNavigation.topEntryID, shelfEntryID)

    await matchGate.open()
    try? await Task.sleep(for: .milliseconds(200))

    XCTAssertEqual(model.exploreNavigation.topEntryID, shelfEntryID)
    XCTAssertFalse(model.recommendNavigation.isResolvingDetailTarget(entryID: slowEntry.id))
    XCTAssertEqual(
      model.recommendNavigation.detailTarget(forEntryID: slowEntry.id)?.apiMediaId,
      slowItem.apiMediaId)
  }

  /// 目标交接后返回列表：焦点预载抑制键应是列表上的来源卡，而不是 TMDB 目标。
  func testTargetHandoffPopSuppressesSourceCardFocusPreload() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试电影", type: "电影")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    let settled = await waitForDetailSettled(coordinator, entry: entry)
    let target = try XCTUnwrap(settled)
    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    coordinator.path.removeLast()
    XCTAssertTrue(
      service.mediaPreloader.isFocusPreloadSuppressed(for: item.id, stackID: coordinator.id),
      "返回列表后应抑制来源卡的焦点预载"
    )
  }

  /// 来源栈确认未返回时切到另一个 Tab 并打开 Top Shelf 深链：
  /// 来源栈失去交互后只回退来源，迟到结果不能改页，也不能碰新栈的预载。
  func testTopShelfDeepLinkOnAnotherStackSettlesPendingSourceWithoutTouchingNewStack() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(nil, waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let slowItem = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let shelfItem = MediaInfo(
      tmdb_id: 777, source: "themoviedb", title: "主屏条目", type: "电影")
    let sourceCoordinator = ImageNavigationCoordinator(apiService: service)
    let shelfCoordinator = ImageNavigationCoordinator(apiService: service)
    sourceCoordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    shelfCoordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    defer {
      sourceCoordinator.retire()
      shelfCoordinator.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let opened = await handler.openMediaDetail(
      slowItem, in: sourceCoordinator, sourceToken: sourceCoordinator.sourceToken())
    let slowEntry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(sourceCoordinator.isResolvingDetailTarget(entryID: slowEntry.id))

    // 用户切到另一个 Tab：来源栈失去交互；待确认立即结算到来源，不再等请求或超时。
    sourceCoordinator.setStackPresentation(isSelected: false, scenePhase: .active)
    XCTAssertFalse(sourceCoordinator.isResolvingDetailTarget(entryID: slowEntry.id))
    XCTAssertEqual(
      sourceCoordinator.detailTarget(forEntryID: slowEntry.id)?.apiMediaId,
      slowItem.apiMediaId)
    shelfCoordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    let shelfEntry = ImageNavigationEntry(
      route: .media(shelfItem), presentationStyle: .direct)
    shelfCoordinator.openExternal(shelfEntry, startsMediaLoad: true)

    await matchGate.open()
    try? await Task.sleep(for: .milliseconds(100))

    XCTAssertEqual(shelfCoordinator.topEntryID, shelfEntry.id)
    XCTAssertNotNil(shelfCoordinator.preloadTask(for: shelfEntry))
    // 来源栈已不交互：确认只回退来源，不改页。
    XCTAssertFalse(sourceCoordinator.isResolvingDetailTarget(entryID: slowEntry.id))
    XCTAssertEqual(
      sourceCoordinator.detailTarget(forEntryID: slowEntry.id)?.apiMediaId,
      slowItem.apiMediaId)
    // 来源页仍在后台栈里，它的预载 owner 不应被新栈的深链释放。
    XCTAssertNotNil(sourceCoordinator.preloadTask(for: slowEntry))
  }

  /// 另一个栈的确认还没返回时打开 Top Shelf 深链：旧确认取消，当前详情、焦点交接与预载都属于新入口。
  func testTopShelfExternalEntryCancelsPendingDetailResolution() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(nil, waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let slowItem = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let shelfItem = MediaInfo(
      tmdb_id: 777, source: "themoviedb", title: "主屏条目", type: "电影")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer {
      coordinator.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let opened = await handler.openMediaDetail(
      slowItem, in: coordinator, sourceToken: coordinator.sourceToken())
    let slowEntry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(coordinator.isResolvingDetailTarget(entryID: slowEntry.id))

    let shelfEntry = ImageNavigationEntry(
      route: .media(shelfItem), presentationStyle: .direct)
    coordinator.openExternal(shelfEntry, startsMediaLoad: true)

    XCTAssertEqual(coordinator.topEntryID, shelfEntry.id)
    XCTAssertNil(coordinator.detailTarget(forEntryID: slowEntry.id))
    XCTAssertNotNil(coordinator.preloadTask(for: shelfEntry))

    await matchGate.open()
    try? await Task.sleep(for: .milliseconds(100))
    XCTAssertEqual(coordinator.topEntryID, shelfEntry.id)
    XCTAssertNil(coordinator.detailTarget(forEntryID: slowEntry.id))
  }

  /// 确认期间 Pop：确认任务取消，来源预载 owner 释放，迟到结果不改页。
  func testPopWhilePendingCancelsDetailResolution() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8),
      waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(
      apiService: service, removedLifecycleRetention: .milliseconds(20))
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer {
      coordinator.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let opened = await handler.openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/mapping/match")
    }
    XCTAssertTrue(coordinator.isResolvingDetailTarget(entryID: entry.id))

    coordinator.path.removeLast()
    XCTAssertNil(coordinator.topEntryID)
    await matchGate.open()
    await waitUntil(timeout: 3) {
      coordinator.detailTarget(forEntryID: entry.id) == nil
    }
    XCTAssertNil(coordinator.detailTarget(forEntryID: entry.id))
    await waitUntil(timeout: 3) {
      service.mediaPreloader.peekTask(for: item) == nil
    }
    XCTAssertNil(service.mediaPreloader.peekTask(for: item))
  }

  /// 映射响应被卡住时，按下也必须立即入栈并显示来源页；不能等识别返回才转场。
  func testDefaultDetailOpenPushesBeforeMappingReturns() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSearcher(service, backendVersion: "v3.2.9")
    let matchGate = CompatibilityEndpointAsyncGate()
    await stub.setMediaMappingMatchResponse(nil, waitFor: matchGate)
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(douban_id: "123", source: "douban", title: "测试剧", type: "电视剧")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer {
      coordinator.retire()
      Task { await matchGate.open() }
    }
    let handler = MediaActionHandler(apiService: service)

    let started = ContinuousClock.now
    let opened = await handler.openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    let elapsed = ContinuousClock.now - started
    defer { Task { await matchGate.open() } }

    XCTAssertLessThan(elapsed, .milliseconds(500), "按下后必须立即入栈")
    XCTAssertEqual(coordinator.topEntryID, entry.id)
    XCTAssertTrue(coordinator.isResolvingDetailTarget(entryID: entry.id))
    let visible = try XCTUnwrap(coordinator.detailTarget(for: entry))
    XCTAssertEqual(visible.apiMediaId, item.apiMediaId)
    XCTAssertNil(visible.tmdb_id)
    await matchGate.open()
  }

  /// 电影自带有效 tmdb_id、不需要确认季号：入栈即为 TMDB 目标，不进入待确认。
  func testMovieWithTMDBIdPushesTargetImmediately() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let item = MediaInfo(
      tmdb_id: 456, douban_id: "123", source: "douban", media_id: "123",
      title: "测试电影", type: "电影")
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)

    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))
    guard case .media(let target) = entry.route else { return XCTFail("应打开 TMDB 详情页") }
    XCTAssertEqual(target.tmdb_id, 456)
    XCTAssertNotNil(coordinator.preloadTask(for: entry))
  }

  /// 焦点命中共享映射时，预载候选从原来源切到 TMDB 目标，只保留目标详情预载。
  func testFocusPreloadSwitchesCandidateToConfirmedTMDBTarget() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    await stub.setDetailLoadResponse(
      Data(#"{"tmdb_id":456,"source":"themoviedb","title":"目标电影","type":"电影"}"#.utf8),
      path: "/api/v1/media/456")
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.confirmedTMDBTarget(for: source) != nil
    }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: source))
    await waitUntil(timeout: 3) { preloader.isFocusCandidate(confirmed.id) }

    XCTAssertEqual(confirmed.tmdb_id, 456)
    XCTAssertNil(preloader.peekTask(for: source), "原来源详情预载应释放")
    XCTAssertNotNil(preloader.peekTask(for: confirmed))
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/media/456")
    }
  }

  /// 焦点移走后释放已切换的 TMDB 目标，并清掉源到目标的临时关系。
  func testFocusMoveReleasesConfirmedTargetPreload() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let other = MediaInfo(
      douban_id: "999", source: "douban", title: "另一部电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.confirmedTMDBTarget(for: source) != nil
    }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: source))
    await waitUntil(timeout: 3) { preloader.isFocusCandidate(confirmed.id) }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: other))
    XCTAssertFalse(preloader.isFocusCandidate(confirmed.id))
    XCTAssertNil(preloader.peekTask(for: confirmed))
    XCTAssertNil(preloader.confirmedTMDBTarget(for: source))
  }

  /// 焦点已经预载好 TMDB 目标时，点击直接复用同一个预载任务。
  func testDefaultDetailOpenReusesConfirmedTargetPreload() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.confirmedTMDBTarget(for: source) != nil
    }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: source))
    await waitUntil(timeout: 3) { preloader.isFocusCandidate(confirmed.id) }
    let preloadedTask = try XCTUnwrap(preloader.peekTask(for: confirmed))

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      source, in: coordinator, sourceToken: coordinator.sourceToken())
    let entry = try XCTUnwrap(opened)
    guard case .media(let routeTarget) = entry.route else {
      return XCTFail("应打开 TMDB 详情页")
    }
    XCTAssertEqual(routeTarget.tmdb_id, 456)
    XCTAssertFalse(coordinator.isResolvingDetailTarget(entryID: entry.id))

    let navigationTask = try XCTUnwrap(coordinator.preloadTask(for: entry))
    XCTAssertTrue(navigationTask === preloadedTask)
  }

  /// 映射命中但目标季未确认时，预载不能提前切到 TMDB，否则点击仍会回原来源。
  func testFocusPreloadDoesNotSwitchCandidateWhenSeasonUnconfirmed() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"tv","season":2,"tmdb_id":456,"tmdb_type":"tv"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "测试剧", type: "电视剧", season: 2)
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.peekTask(for: source)?.tmdbTarget != nil
    }

    XCTAssertTrue(preloader.isFocusCandidate(source.id))
    XCTAssertNotNil(preloader.peekTask(for: source))
    let paths = await stub.requestPaths()
    XCTAssertFalse(paths.contains("/api/v1/media/456"))
  }

  /// 从焦点预载切到 TMDB 目标后，push 和 pop 都必须释放临时确认关系。
  func testConfirmedTargetMapClearsAfterPushAndPop() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.confirmedTMDBTarget(for: source) != nil
    }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: source))

    let opened = await MediaActionHandler(apiService: service).openMediaDetail(
      source, in: coordinator, sourceToken: coordinator.sourceToken())
    _ = try XCTUnwrap(opened)
    XCTAssertNil(
      preloader.confirmedTMDBTarget(for: source),
      "pin 接管目标预载后，临时确认关系应释放")

    coordinator.path.removeLast()
    XCTAssertNil(preloader.confirmedTMDBTarget(for: source))
    XCTAssertNil(preloader.peekTask(for: confirmed))
  }

  /// 快捷订阅菜单在映射切换后使用 TMDB 目标的订阅状态和操作目标。
  func testQuickSubscribeUsesConfirmedTargetState() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.confirmedTMDBTarget(for: source) != nil
    }
    let confirmed = try XCTUnwrap(preloader.confirmedTMDBTarget(for: source))
    let switched = try XCTUnwrap(preloader.switchedTMDBTarget(for: source))
    XCTAssertEqual(switched.id, confirmed.id)
    let targetTask = try XCTUnwrap(preloader.peekTask(for: confirmed))
    targetTask.isSubscribed = true

    let subscribeItem = MediaDetailMenuPolicy.subscriptionTarget(
      for: source, confirmedTarget: switched)
    XCTAssertEqual(subscribeItem.apiMediaId, confirmed.apiMediaId)
    XCTAssertEqual(preloader.peekTask(for: subscribeItem)?.isSubscribed, true)
    XCTAssertNil(preloader.peekTask(for: source))
  }

  /// 关闭默认跳转时只查到映射、不切预载候选；快捷订阅继续用原来源和原来源订阅状态。
  func testQuickSubscribeKeepsSourceTargetWhenDefaultOpenDisabled() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    await stub.setSubscriptionLookupResponse(
      Data(#"{"id":701,"type":"电影","media_source":"douban","media_id":"123"}"#.utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(false)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.peekTask(for: source)?.backendConfirmedTMDBTarget != nil
    }
    XCTAssertNil(
      preloader.switchedTMDBTarget(for: source),
      "关闭默认跳转时只查映射，不应切 TMDB 候选")
    let sourceTask = try XCTUnwrap(preloader.peekTask(for: source))
    sourceTask.isSubscribed = true

    let subscribeItem = MediaDetailMenuPolicy.subscriptionTarget(
      for: source, confirmedTarget: preloader.switchedTMDBTarget(for: source))
    XCTAssertEqual(subscribeItem.apiMediaId, source.apiMediaId)
    XCTAssertEqual(preloader.peekTask(for: subscribeItem)?.isSubscribed, true)

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(subscribeItem, expectedSubscribed: true)
    await waitUntil(timeout: 3) {
      handler.unsubscribeConfirmationMessage != nil || !handler.notificationMessage.isEmpty
    }
    XCTAssertNil(handler.editorRequest)
    XCTAssertNotNil(handler.unsubscribeConfirmationMessage)
  }

  /// 电影与剧集共用数字 ID：映射电影的取消必须冻结电影记录 ID，不能走媒体级 DELETE。
  func testMappedMovieCancelFreezesExactRecordForMenuAndDetail() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configureSubscriber(service, backendVersion: "v3.2.9")
    // TMDB 456 同时也是剧集订阅编号；媒体级 DELETE 会连带删除剧集，这里只允许删电影记录 701。
    await stub.setSubscriptionLookupResponse(
      Data(
        #"{"id":701,"type":"电影","tmdbid":456,"media_source":"themoviedb","media_id":"456"}"#
          .utf8))
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let target = MediaInfo(
      tmdb_id: 456, source: "themoviedb", title: "来源电影", type: "电影")

    let handler = SubscriptionHandler(apiService: service)
    handler.handleSubscribe(
      target, expectedSubscribed: true, movieMappingSource: source)
    await waitUntil(timeout: 3) {
      handler.unsubscribeConfirmationMessage != nil
        || !handler.notificationMessage.isEmpty
    }
    XCTAssertNotNil(handler.unsubscribeConfirmationMessage)
    handler.confirmUnsubscribe()
    await waitUntil(timeout: 3) {
      await stub.requestPaths().contains("/api/v1/subscribe/701")
    }

    let viewModel = MediaDetailViewModel(detail: target, apiService: service)
    let confirmation = try await viewModel.prepareHeaderUnsubscribeConfirmation()
    let verified = try XCTUnwrap(confirmation)
    XCTAssertEqual(verified.subscriptionID, 701)
    let didCancel = await viewModel.cancelSubscription(confirmation: verified)
    XCTAssertTrue(didCancel)

    let paths = await stub.requestPaths()
    let methods = await stub.requestMethods()
    let deletes = zip(paths, methods).filter { $0.1 == "DELETE" }.map(\.0)
    XCTAssertEqual(deletes, ["/api/v1/subscribe/701", "/api/v1/subscribe/701"])
    XCTAssertFalse(deletes.contains("/api/v1/subscribe/media/456"))
  }

  /// 目标已被另一个导航栈持有时，焦点预载不切换候选，也不留下脱焦的映射关系。
  func testFocusPreloadDoesNotSwitchWhenTargetAlreadyOwnedByAnotherStack() async throws {
    installStub()
    defer { APIService.removeURLProtocolForTesting(CompatibilityEndpointURLProtocol.self) }
    let stub = CompatibilityEndpointURLProtocol.stub
    await stub.reset()

    let service = APIService.isolatedTestingInstance()
    try configure(service, backendVersion: "v3.2.9")
    await stub.setMediaMappingResponse(
      Data(
        #"{"success":true,"data":{"media_source":"douban","media_id":"123","type":"movie","tmdb_id":456,"tmdb_type":"movie"}}"#
          .utf8))
    let restoreSetting = overrideDefaultOpenTMDBDetail(true)
    defer { restoreSetting() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "来源电影", type: "电影")
    let target = MediaInfo(
      tmdb_id: 456, source: "tmdb", title: "来源电影", type: "电影")
    let preloader = service.mediaPreloader
    defer { preloader.tearDown() }
    let otherOwner = UUID()
    XCTAssertNotNil(preloader.acquireNavigation(for: target, owner: otherOwner))

    XCTAssertNotNil(preloader.preloadFocusedCandidateIfNeeded(for: source))
    await waitUntil(timeout: 3) {
      preloader.peekTask(for: source)?.tmdbTarget != nil
    }

    XCTAssertTrue(preloader.isFocusCandidate(source.id))
    XCTAssertNil(preloader.switchedTMDBTarget(for: source))
    XCTAssertNotNil(preloader.peekTask(for: source))
    XCTAssertNotNil(preloader.peekTask(for: target), "已有导航任务应保持")

    preloader.releaseNavigation(
      for: target, owner: otherOwner, stackID: UUID(),
      size: CGSize(width: 1920, height: 1080))
  }

  /// 只改本用例的目标设置，结束后恢复，避免影响同一进程里的其他用例。
  private func overrideDefaultOpenTMDBDetail(_ enabled: Bool) -> () -> Void {
    let key = SystemViewModel.defaultOpenTMDBDetailKey
    let original = UserDefaults.standard.object(forKey: key)
    UserDefaults.standard.set(enabled, forKey: key)
    return {
      if let original {
        UserDefaults.standard.set(original, forKey: key)
      } else {
        UserDefaults.standard.removeObject(forKey: key)
      }
    }
  }

  /// 默认入口按下即返回；这里只等确认落定，再读当前呈现目标。
  private func waitForDetailSettled(
    _ coordinator: ImageNavigationCoordinator,
    entry: ImageNavigationEntry,
    timeout: TimeInterval = 3
  ) async -> MediaInfo? {
    await waitUntil(timeout: timeout) {
      !coordinator.isResolvingDetailTarget(entryID: entry.id)
    }
    return coordinator.detailTarget(for: entry)
  }

  private func waitUntil(
    timeout: TimeInterval,
    condition: @MainActor () async -> Bool
  ) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if await condition() { return }
      try? await Task.sleep(for: .milliseconds(20))
    }
  }
}
