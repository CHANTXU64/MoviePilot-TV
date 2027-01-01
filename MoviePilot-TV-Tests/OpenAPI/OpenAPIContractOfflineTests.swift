import XCTest

@testable import MoviePilot_TV

final class OpenAPIContractOfflineTests: XCTestCase {
  func testBluRayStorageContractTracksLocalListAndBinaryDownload() throws {
    for version in ["v3.2.5", "v3.2.6", "v3.3.5"] {
      let operations = TVAPIContractCatalog.operations(backendVersion: version)
      let storage = operations.filter { $0.pathTemplate.hasPrefix("/storage/") && $0.method == "POST" }
      if version == "v3.2.5" { XCTAssertTrue(storage.isEmpty); continue }
      XCTAssertEqual(Set(storage.map(\.pathTemplate)), ["/storage/list", "/storage/agent/list", "/storage/download"])
      for item in storage {
        XCTAssertEqual(Set(item.bodyFields.filter(\.alwaysSent).map(\.name)), ["storage", "path", "type", "name"])
        let download = item.pathTemplate == "/storage/download"
        XCTAssertEqual(item.responseKind, download ? .binary : .moviePilotEnvelope)
        for name in ["modify_time_ns", "change_time_ns"] {
          XCTAssertEqual(item.bodyFields.first { $0.name == name }?.jsonType, .integer)
          if !download {
            XCTAssertEqual(item.dependedResponseFields.first { $0.name == name }?.jsonType, .string)
          }
        }
      }
    }
  }

  func testMediaStatusContractChecksBothObjectArraysAndTheirFields() throws {
    let operation = try XCTUnwrap(TVAPIContractCatalog.operations.first { $0.operationID == "POST /media/status" })
    func report(
      bodyArray: Bool = true, responseArray: Bool = true, wrapped: Bool = false, missing: String = ""
    ) throws -> OpenAPIContractReport {
      func schema(_ fields: [String: String], array: Bool) -> JSONValue {
        let properties = fields.filter { $0.key != missing }.mapValues { JSONValue.object(["type": .string($0)]) }
        let item = JSONValue.object(["type": .string("object"), "properties": .object(properties)])
        return array ? .object(["type": .string("array"), "items": item]) : item
      }
      let body = schema([
        "media_id": "string", "media_source": "string", "mtype": "string",
        "title": "string", "year": "string", "season": "integer",
      ], array: bodyArray)
      let response = schema(["item_id": "string", "server": "string", "subscribed": "boolean"], array: responseArray)
      let envelope = JSONValue.object([
        "type": .string("object"),
        "properties": .object(["data": .object(["anyOf": .array([response, .object(["type": .string("null")])])])]),
      ])
      let document = try makeDocument(paths: [
        "/api/v1/media/status": .object(["post": .object([
          "requestBody": .object(["content": .object(["application/json": .object(["schema": body])])]),
          "responses": successResponse(schema: wrapped ? envelope : response),
        ])])
      ])
      return OpenAPIContractChecker.check(live: document, baseline: nil, catalog: [operation])
    }
    let valid = try report()
    XCTAssertTrue(valid.failures.isEmpty, valid.formattedDescription)
    XCTAssertTrue(try report(wrapped: true).failures.isEmpty)
    XCTAssertTrue(try report(bodyArray: false).failures.contains { $0.kind == .bodyFieldTypeMismatch })
    XCTAssertTrue(try report(responseArray: false).failures.contains { $0.kind == .responseStructureChanged })
    XCTAssertTrue(try report(missing: "season").failures.contains { $0.kind == .undeclaredBodyField })
    XCTAssertTrue(try report(missing: "server").failures.contains { $0.kind == .responseFieldMissing })
  }

  func testMediaStatusCatalogRequiresBatchSupportAndGatesServerName() throws {
    for version in [nil, "dev", "v3.2.0", "v3.2.1", "v3.2.7", "v3.2.8", "v3.3.8"] {
      let matches = TVAPIContractCatalog.operations(backendVersion: version).filter { $0.pathTemplate == "/media/status" }
      guard let version, version != "dev", version != "v3.2.0" else {
        XCTAssertTrue(matches.isEmpty)
        continue
      }
      XCTAssertEqual(matches.count, 1)
      let status = try XCTUnwrap(matches.first)
      XCTAssertEqual(status.method, "POST")
      XCTAssertEqual(Set(status.bodyFields.map(\.name)), ["media_source", "media_id", "title", "year", "season", "mtype"])
      XCTAssertEqual(status.bodyFields.filter(\.alwaysSent).map(\.name), ["mtype"])
      let expectsServer = ["v3.2.8", "v3.3.8"].contains(version)
      XCTAssertEqual(status.dependedResponseFields.map(\.name), expectsServer
        ? ["item_id", "subscribed", "server"] : ["item_id", "subscribed"])
    }
  }

  func testParsesRefAndNullableAnyOf() throws {
    let document = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ])
            ]),
            "responses": .object([
              "200": .object([
                "content": .object([
                  "application/json": .object([
                    "schema": .object([
                      "$ref": .string("#/components/schemas/Response_Item_")
                    ])
                  ])
                ])
              ])
            ]),
          ])
        ])
      ],
      schemas: [
        "Response_Item_": .object([
          "type": .string("object"),
          "required": .array([.string("success"), .string("message"), .string("data")]),
          "properties": .object([
            "success": .object(["type": .string("boolean")]),
            "message": .object(["type": .string("string")]),
            "data": .object([
              "anyOf": .array([
                .object(["$ref": .string("#/components/schemas/Item")]),
                .object(["type": .string("null")]),
              ])
            ]),
          ]),
        ]),
        "Item": .object([
          "type": .string("object"),
          "required": .array([.string("name")]),
          "properties": .object([
            "name": .object(["type": .string("string")]),
            "count": .object([
              "anyOf": .array([
                .object(["type": .string("integer")]),
                .object(["type": .string("null")]),
              ])
            ]),
          ]),
        ]),
      ]
    )

    let operation = try XCTUnwrap(
      OpenAPIOperationLoader.load(method: "GET", template: "/sample", document: document)
    )
    XCTAssertEqual(operation.parameters.first?.name, "title")
    XCTAssertEqual(operation.innerDataSchema?.properties["name"]?.kind, .string)
    XCTAssertEqual(operation.innerDataSchema?.properties["count"]?.nullable, true)
  }

  func testMatchesPathTemplatesWithDifferentParameterNames() {
    XCTAssertTrue(
      OpenAPIPathIndex.pathsMatch("/subscribe/{id}", "/api/v1/subscribe/{subscribe_id}")
    )
    XCTAssertFalse(
      OpenAPIPathIndex.pathsMatch("/subscribe/", "/api/v1/subscribe/{subscribe_id}")
    )
    XCTAssertTrue(
      OpenAPIPathIndex.pathsMatch("/system/setting/public/Storages", "/system/setting/public/{key}")
    )
  }

  /// 契约模板匹配必须拒绝"静态段 ↔ 参数段"：`/media/mapping` 不是 `/media/{media_id}`。
  func testTemplateMatchingSeparatesLiteralFromParameter() {
    XCTAssertTrue(OpenAPIPathIndex.templatesMatch("/media/{id}", "/media/{media_id}"))
    XCTAssertTrue(OpenAPIPathIndex.templatesMatch("/media/mapping", "/media/mapping"))
    XCTAssertFalse(OpenAPIPathIndex.templatesMatch("/media/mapping", "/media/{media_id}"))
    XCTAssertFalse(OpenAPIPathIndex.templatesMatch("/subscribe/123", "/subscribe/{id}"))
  }

  /// 经 `OpenAPIContractChecker.check` 入口验证静态路径不会被同级参数路径顶替。
  func testCheckerDoesNotMatchStaticPathToParameterizedSibling() throws {
    let mediaDetailOp: JSONValue = .object([
      "parameters": .array([
        .object([
          "name": .string("media_id"),
          "in": .string("path"),
          "required": .bool(true),
          "schema": .object(["type": .string("string")]),
        ])
      ]),
      "responses": successResponse(schema: .object(["type": .string("object")])),
    ])
    let mediaMappingOp: JSONValue = .object([
      "parameters": .array([
        .object([
          "name": .string("media_id"),
          "in": .string("query"),
          "required": .bool(true),
          "schema": .object(["type": .string("string")]),
        ])
      ]),
      "responses": successResponse(schema: .object(["type": .string("object")])),
    ])
    let mappingCatalog = [
      TVAPIOperationBuilder.get(
        "/media/mapping",
        query: [TVAPIParam.query("media_id", alwaysSent: true)],
        coverage: [.liveReadOnly]
      )
    ]

    // 1) live 删除了 /media/mapping、只剩 /media/{media_id}：必须报 pathMissing，不得误配。
    let missingLive = try makeDocument(paths: [
      "/api/v1/media/{media_id}": .object(["get": mediaDetailOp])
    ])
    let missingReport = OpenAPIContractChecker.check(
      live: missingLive, baseline: nil, catalog: mappingCatalog)
    XCTAssertTrue(
      missingReport.failures.contains {
        $0.kind == .pathMissing && $0.operationID == "GET /media/mapping"
      },
      missingReport.formattedDescription
    )

    // 2) baseline 只有 /media/{media_id}，live 新增 /media/mapping：
    //    应报 catalogMissing（review），不能把 /media/mapping 拿去跟 /media/{media_id} 比出 failure。
    let addedLive = try makeDocument(paths: [
      "/api/v1/media/{media_id}": .object(["get": mediaDetailOp]),
      "/api/v1/media/mapping": .object(["get": mediaMappingOp]),
      "/api/v1/media/unregistered_static": .object(["get": simpleGET()]),
    ])
    let addedReport = OpenAPIContractChecker.check(
      live: addedLive, baseline: missingLive, catalog: mappingCatalog)
    XCTAssertTrue(addedReport.failures.isEmpty, addedReport.formattedDescription)
    XCTAssertTrue(
      addedReport.reviews.contains {
        $0.kind == .catalogMissing && $0.operationID == "GET /media/mapping"
      },
      addedReport.formattedDescription
    )
    // 3) 同族新增的未登记静态接口不能被 catalogMatches 误当成已登记的 /media/{media_id} 吞掉。
    XCTAssertTrue(
      addedReport.infos.contains {
        $0.kind == .relatedEndpointAdded && $0.operationID == "GET /media/unregistered_static"
      },
      addedReport.formattedDescription
    )
  }

  func testMissingPathIsFailure() throws {
    let live = try makeDocument(paths: [:])
    let catalog = [
      TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .pathMissing })
  }

  func testMissingMethodIsFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": simpleGET()
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.mutation("PUT", "/subscribe/", coverage: [.liveReadOnly])
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .methodMissing })
  }

  func testNewRequiredParameterIsFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/media/search": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ]),
              .object([
                "name": .string("auth_code"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ]),
            ]),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [TVAPIParam.query("title", alwaysSent: true)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .missingRequiredParameter })
  }

  func testUndeclaredTVParameterIsFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/media/search": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ])
            ]),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [
          TVAPIParam.query("title", alwaysSent: true),
          TVAPIParam.query("legacy_source"),
        ],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .undeclaredParameter })
  }

  func testResponseRequiredFieldBecomingNullableAgainstBaselineIsFailure() throws {
    let tokenProperties: [String: JSONValue] = [
      "access_token": .object(["type": .string("string")]),
      "token_type": .object(["type": .string("string")]),
      "user_name": .object(["type": .string("string")]),
    ]
    let baseline = try makeDocument(
      paths: [
        "/api/v1/login/access-token": .object([
          "post": tokenLoginOperation(
            tokenProperties: tokenProperties,
            required: ["access_token", "token_type", "user_name"]
          )
        ])
      ]
    )
    var liveProperties = tokenProperties
    liveProperties["access_token"] = .object([
      "anyOf": .array([
        .object(["type": .string("string")]),
        .object(["type": .string("null")]),
      ])
    ])
    let live = try makeDocument(
      paths: [
        "/api/v1/login/access-token": .object([
          "post": tokenLoginOperation(tokenProperties: liveProperties, required: ["token_type", "user_name"])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.mutation(
        "POST",
        "/login/access-token",
        body: [
          TVAPIFields.field("username", .string, required: true),
          TVAPIFields.field("password", .string, required: true),
        ],
        response: .raw,
        requiredResponse: [TVAPIFields.field("access_token", .string, required: true)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .responseFieldNullability })
  }

  func testUnusedNewEndpointIsInfoNotFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object(["get": simpleGET()]),
        "/api/v1/subscribe/check": .object(["post": simpleGET()]),
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: live, catalog: catalog)
    XCTAssertTrue(report.failures.isEmpty)
    XCTAssertTrue(report.infos.contains { $0.kind == .unusedEndpoint })
  }

  func testRelatedEndpointAddedAgainstBaselineIsReported() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object(["get": simpleGET()])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object(["get": simpleGET()]),
        "/api/v1/subscribe/check": .object(["post": simpleGET()]),
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(report.infos.contains { $0.kind == .relatedEndpointAdded })
    XCTAssertTrue(report.coverageGaps.contains { $0.kind == .relatedUnevaluated })
    XCTAssertFalse(report.failures.contains { $0.kind == .relatedEndpointAdded })
  }

  func testRoundTripNewWritableFieldAgainstBaselineIsReview() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "put": bodyOperation(properties: [
            "name": .object(["type": .string("string")]),
            "type": .object(["type": .string("string")]),
          ])
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "put": bodyOperation(properties: [
            "name": .object(["type": .string("string")]),
            "type": .object(["type": .string("string")]),
            "music_type": .object([
              "anyOf": .array([
                .object(["type": .string("string")]),
                .object(["type": .string("null")]),
              ])
            ]),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.mutation(
        "PUT",
        "/subscribe/",
        body: [
          TVAPIFields.field("name", .string, required: true),
          TVAPIFields.field("type", .string, required: true),
        ],
        roundTrip: true,
        coverage: [.liveSideEffect]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(report.reviews.contains { $0.kind == .newWritableField && $0.path.contains("music_type") })
    XCTAssertTrue(report.hasBlockingFindings)
  }

  func testExceptionSuppressesKnownMismatch() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/media/search": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ]),
              .object([
                "name": .string("media_source"),
                "in": .string("query"),
                "required": .bool(false),
                "schema": .object([
                  "type": .string("array"),
                  "items": .object(["type": .string("string")]),
                ]),
              ]),
            ]),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [
          TVAPIParam.query("title", alwaysSent: true),
          TVAPIParam.query("media_source"),
        ],
        coverage: [.liveReadOnly]
      )
    ]
    let withoutException = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(withoutException.failures.contains { $0.kind == .parameterTypeMismatch })

    let withException = OpenAPIContractChecker.check(
      live: live,
      baseline: nil,
      catalog: catalog,
      exceptions: [
        OpenAPIException(
          id: "media.search.media_source-query-array",
          operation: "GET /media/search",
          kind: .parameterTypeMismatch,
          path: "query.media_source",
          reason: "test"
        )
      ]
    )
    XCTAssertTrue(withException.failures.filter { $0.kind == .parameterTypeMismatch }.isEmpty)
    XCTAssertTrue(withException.infos.contains { $0.excepted && $0.kind == .parameterTypeMismatch })
  }

  func testUnsupportedSchemaIsFailureNotPass() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": .object([
            "responses": successResponse(
              schema: .object([
                "not": .object(["type": .string("string")])
              ])
            )
          ])
        ])
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .unverifiedSchema })
  }

  func testDescriptionOnlyChangeIsNotFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": .object([
            "summary": .string("old"),
            "description": .string("old docs"),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": .object([
            "summary": .string("new"),
            "description": .string("new docs"),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(report.failures.isEmpty)
    XCTAssertTrue(report.reviews.isEmpty)
  }

  func testCatalogOperationIDsAreUnique() {
    let ids = TVAPIContractCatalog.operations.map(\.operationID)
    XCTAssertEqual(ids.count, Set(ids).count, ids.joined(separator: "\n"))
  }

  func testCommittedExceptionsAndBaselineParse() throws {
    let exceptions = try OpenAPIContractSupport.loadExceptions()
    XCTAssertTrue(exceptions.contains { $0.id == "media.search.media_source-query-array" })
    XCTAssertTrue(exceptions.contains { $0.id == "subscribe.fork.id-int-or-string" })

    // 基线刷新是有意为之的摩擦：换基线时必须同时改这一处期望值，避免快照被悄悄替换。
    let baseline = try OpenAPIContractSupport.loadDocument("openapi-baseline.json")
    XCTAssertEqual(baseline.title, "MoviePilot")
    XCTAssertEqual(baseline.version, "v3.4.1")
    XCTAssertFalse(baseline.paths.isEmpty)

    let fork = try XCTUnwrap(
      OpenAPIOperationLoader.load(
        method: "POST",
        template: "/subscribe/fork",
        document: baseline
      )
    )
    let forkData = try XCTUnwrap(fork.innerDataSchema)
    XCTAssertEqual(forkData.ref, "#/components/schemas/IdData")
    let forkID = try XCTUnwrap(forkData.properties["id"])
    XCTAssertEqual(forkID.kind, .union)
    XCTAssertEqual(forkID.types, ["integer", "string", "null"])
    XCTAssertTrue(forkID.nullable)
  }

  func testSourceScannerMapsInterpolatedSubscribePath() {
    let literals = TVAPIContractSourceScanner.extractPathLiterals(
      from: #"let endpoint = "/subscribe/\(id)""#
    )
    XCTAssertEqual(literals, ["/subscribe/\\(id)"])
    let normalized = TVAPIContractSourceScanner.normalizeSourcePath("/subscribe/\\(id)")
    XCTAssertTrue(OpenAPIPathIndex.pathsMatch(normalized, "/subscribe/{subscribe_id}"))
  }

  func testResponseRequiredRemovedWithoutNullableChangeIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: ["name": .object(["type": .string("string")])],
            required: ["name"]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: ["name": .object(["type": .string("string")])],
            required: []
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/subscribe/",
        requiredResponse: [TVAPIFields.field("name", .string, required: true)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldPresence && $0.path.contains("name")
      },
      report.formattedDescription
    )
  }

  func testRequestFieldBecomingRequiredWhileStillNullableIsFailureIfNotAlwaysSent() throws {
    let optionalNote: [String: JSONValue] = [
      "name": .object(["type": .string("string")]),
      "note": .object([
        "anyOf": .array([
          .object(["type": .string("string")]),
          .object(["type": .string("null")]),
        ])
      ]),
    ]
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "put": bodyOperation(properties: optionalNote, required: [])
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "put": bodyOperation(properties: optionalNote, required: ["note"])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.mutation(
        "PUT",
        "/subscribe/",
        body: [
          TVAPIFields.field("name", .string, required: true),
          TVAPIFields.field("note", .string, alwaysSent: false),
        ],
        coverage: [.liveSideEffect]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains { finding in
        finding.kind == OpenAPIFindingKind.missingRequiredBodyField
          && finding.path.contains("note")
      },
      report.formattedDescription
    )
  }

  func testArrayItemNullabilityChangeIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: ["name": .object(["type": .string("string")])],
            required: ["name"]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: [
              "name": .object([
                "anyOf": .array([
                  .object(["type": .string("string")]),
                  .object(["type": .string("null")]),
                ])
              ])
            ],
            required: ["name"]
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/subscribe/",
        requiredResponse: [TVAPIFields.field("name", .string, required: true)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldNullability && $0.path.contains("name")
      },
      report.formattedDescription
    )
  }

  func testPagedListItemTypeChangeIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/history/transfer": .object([
          "get": objectGET(
            properties: [
              "total": .object(["type": .string("integer")]),
              "list": .object([
                "type": .string("array"),
                "items": .object([
                  "type": .string("object"),
                  "properties": .object([
                    "id": .object(["type": .string("integer")]),
                    "title": .object(["type": .string("string")]),
                  ]),
                  "required": .array([.string("id")]),
                ]),
              ]),
            ],
            required: ["list", "total"]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/history/transfer": .object([
          "get": objectGET(
            properties: [
              "total": .object(["type": .string("integer")]),
              "list": .object([
                "type": .string("array"),
                "items": .object([
                  "type": .string("object"),
                  "properties": .object([
                    "id": .object(["type": .string("string")]),
                    "title": .object(["type": .string("string")]),
                  ]),
                  "required": .array([.string("id")]),
                ]),
              ]),
            ],
            required: ["list", "total"]
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/history/transfer",
        dependedResponse: [
          TVAPIFields.field("list", .array),
          TVAPIFields.field("total", .integer),
        ],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("list") && $0.path.contains("id")
      },
      report.formattedDescription
    )
  }

  func testPrimitiveArrayItemTypeChangeIsFailure() throws {
    func subscribeWithSiteItems(_ itemType: String) -> JSONValue {
      arrayGET(
        itemProperties: [
          "sites": .object([
            "type": .string("array"),
            "items": .object(["type": .string(itemType)]),
          ])
        ],
        required: []
      )
    }
    let baseline = try makeDocument(
      paths: ["/api/v1/subscribe/": .object(["get": subscribeWithSiteItems("integer")])]
    )
    let live = try makeDocument(
      paths: ["/api/v1/subscribe/": .object(["get": subscribeWithSiteItems("string")])]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/subscribe/",
        dependedResponse: [TVAPIFields.field("sites", .array, itemType: .integer)],
        coverage: [.liveReadOnly]
      )
    ]
    let withBaseline = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      withBaseline.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("sites")
      },
      withBaseline.formattedDescription
    )
    let liveOnly = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(
      liveOnly.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("sites")
      },
      liveOnly.formattedDescription
    )
  }

  func testPrimitiveArrayItemBecomingNullableIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: [
              "sites": .object([
                "type": .string("array"),
                "items": .object(["type": .string("integer")]),
              ])
            ],
            required: []
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": arrayGET(
            itemProperties: [
              "sites": .object([
                "type": .string("array"),
                "items": .object([
                  "anyOf": .array([
                    .object(["type": .string("integer")]),
                    .object(["type": .string("null")]),
                  ])
                ]),
              ])
            ],
            required: []
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/subscribe/",
        dependedResponse: [TVAPIFields.field("sites", .array, itemType: .integer)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldNullability && $0.path.contains("sites")
      },
      report.formattedDescription
    )
  }

  func testUnionNonFirstBranchNestedChangeIsFailure() throws {
    func profileUnion(secondIDType: String) -> JSONValue {
      objectGET(
        properties: [
          "result": .object([
            "anyOf": .array([
              .object([
                "type": .string("object"),
                "properties": .object([
                  "profile": .object([
                    "type": .string("object"),
                    "properties": .object([
                      "id": .object(["type": .string("integer")])
                    ]),
                  ])
                ]),
              ]),
              .object([
                "type": .string("object"),
                "properties": .object([
                  "profile": .object([
                    "type": .string("object"),
                    "properties": .object([
                      "id": .object(["type": .string(secondIDType)])
                    ]),
                  ])
                ]),
              ]),
            ])
          ])
        ],
        required: []
      )
    }
    let baseline = try makeDocument(
      paths: ["/api/v1/sample": .object(["get": profileUnion(secondIDType: "integer")])]
    )
    let live = try makeDocument(
      paths: ["/api/v1/sample": .object(["get": profileUnion(secondIDType: "string")])]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/sample",
        dependedResponse: [TVAPIFields.field("result", .object)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("id")
      },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.failures.contains { $0.kind == .unverifiedSchema },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.reviews.contains { $0.kind == .unverifiedSchema },
      report.formattedDescription
    )
  }

  func testQueryStringBecomingIntegerIsFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/media/search": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("integer")]),
              ])
            ]),
            "responses": successResponse(schema: .object(["type": .string("object")])),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [TVAPIParam.query("title", alwaysSent: true)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .parameterTypeMismatch })
  }

  func testIntegerResponseBecomingNumberIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/history/transfer": .object([
          "get": objectGET(
            properties: ["total": .object(["type": .string("integer")])],
            required: ["total"]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/history/transfer": .object([
          "get": objectGET(
            properties: ["total": .object(["type": .string("number")])],
            required: ["total"]
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/history/transfer",
        dependedResponse: [TVAPIFields.field("total", .integer)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("total")
      },
      report.formattedDescription
    )
  }

  func testNumberNarrowingToIntegerIsCompatibleForDouble() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/dashboard/storage": .object([
          "get": objectGET(
            properties: ["used_storage": .object(["type": .string("number")])],
            required: ["used_storage"]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/dashboard/storage": .object([
          "get": objectGET(
            properties: ["used_storage": .object(["type": .string("integer")])],
            required: ["used_storage"]
          )
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/dashboard/storage",
        dependedResponse: [TVAPIFields.field("used_storage", .number)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertFalse(
      report.failures.contains { $0.path.contains("used_storage") },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.reviews.contains { $0.path.contains("used_storage") },
      report.formattedDescription
    )
  }

  func testUnionResponseRequiresEveryBranch() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/media/search": .object([
          "get": .object([
            "parameters": .array([
              .object([
                "name": .string("title"),
                "in": .string("query"),
                "required": .bool(true),
                "schema": .object(["type": .string("string")]),
              ])
            ]),
            "responses": successResponse(
              schema: .object([
                "type": .string("array"),
                "items": .object([
                  "oneOf": .array([
                    .object([
                      "type": .string("object"),
                      "properties": .object([
                        "year": .object(["type": .string("string")])
                      ]),
                    ]),
                    .object([
                      "type": .string("object"),
                      "properties": .object([
                        "year": .object(["type": .string("integer")])
                      ]),
                    ]),
                  ])
                ]),
              ])
            ),
          ])
        ])
      ]
    )
    let catalog = [
      TVAPIOperationBuilder.get(
        "/media/search",
        query: [TVAPIParam.query("title", alwaysSent: true)],
        dependedResponse: [TVAPIFields.field("year", .string)],
        coverage: [.liveReadOnly]
      )
    ]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("year")
      },
      report.formattedDescription
    )
  }

  func testJSONSuccessResponseMissingIsFailure() throws {
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": .object([
            "responses": .object([
              "204": .object(["description": .string("No Content")])
            ])
          ])
        ])
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.kind == .unverifiedSchema })
  }

  func testBinaryPlaybackRequiresFileResponsesAndVideoRangeSupport() throws {
    let video = "/mediaserver/stream"
    let subtitle = "/mediaserver/stream-subtitle"
    let live = try makeDocument(paths: [
      "/api/v1" + video: .object(["get": .object(["responses": .object(["200": .object([:])])])]),
      "/api/v1" + subtitle: .object(["get": simpleGET()]),
    ])
    let catalog = [video, subtitle].map { TVAPIOperationBuilder.get($0, response: .binary, coverage: [.urlProtocol]) }
    let report = OpenAPIContractChecker.check(live: live, baseline: nil, catalog: catalog)
    XCTAssertTrue(report.failures.contains { $0.operationID == catalog[0].operationID && $0.path == "response.206" })
    XCTAssertTrue(report.failures.contains { $0.operationID == catalog[1].operationID && $0.path == "response" })
    XCTAssertTrue(report.coverageGaps.contains { $0.operationID == catalog[0].operationID && $0.kind == .opaqueSchema })
  }

  func testJSONSuccessResponseDisappearingAgainstBaselineIsFailure() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object(["get": simpleGET()])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/subscribe/": .object([
          "get": .object([
            "responses": .object([
              "204": .object(["description": .string("No Content")])
            ])
          ])
        ])
      ]
    )
    let catalog = [TVAPIOperationBuilder.get("/subscribe/", coverage: [.liveReadOnly])]
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: catalog)
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .unverifiedSchema || $0.kind == .responseStructureChanged
      },
      report.formattedDescription
    )
  }

  func testDownloadAddNestedOptionalFieldTypeChangeIsFailure() throws {
    let catalog = try downloadAddCatalog()
    let baseline = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(torrentProperties: torrentInProperties(titleType: "string"))
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(torrentProperties: torrentInProperties(titleType: "integer"))
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: [catalog])
    XCTAssertTrue(
      report.failures.contains {
        $0.operationID == "POST /download/add"
          && $0.kind == .bodyFieldTypeMismatch
          && $0.path.contains("torrent_in")
          && $0.path.contains("title")
      },
      report.formattedDescription
    )
  }

  func testDownloadAddUnchangedNestedObjectHasNoBlockingFindings() throws {
    let catalog = try downloadAddCatalog()
    let document = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(torrentProperties: torrentInProperties(titleType: "string"))
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(live: document, baseline: document, catalog: [catalog])
    XCTAssertTrue(
      report.failures.filter { $0.operationID == "POST /download/add" }.isEmpty,
      report.formattedDescription
    )
    XCTAssertTrue(
      report.reviews.filter { $0.operationID == "POST /download/add" }.isEmpty,
      report.formattedDescription
    )
  }

  func testDownloadAddUnrecognizedFieldsOnlyRegisteredFromBackendV3() throws {
    // v2.15.6 没有 allow_unrecognized / requires_confirmation，契约不能无条件要求，
    // 否则对 v2 后端做契约检查会误报缺失字段。
    let legacy = try XCTUnwrap(
      TVAPIContractCatalog.operations(backendVersion: "v2.15.6")
        .first { $0.operationID == "POST /download/add" })
    XCTAssertFalse(legacy.bodyFields.contains { $0.name == "allow_unrecognized" })
    XCTAssertFalse(legacy.dependedResponseFields.contains { $0.name == "requires_confirmation" })

    // 官方 v3.0.0 起两个字段都存在，从该版本起登记。
    let modern = try XCTUnwrap(
      TVAPIContractCatalog.operations(backendVersion: "v3.0.0")
        .first { $0.operationID == "POST /download/add" })
    XCTAssertTrue(modern.bodyFields.contains { $0.name == "allow_unrecognized" })
    XCTAssertTrue(modern.dependedResponseFields.contains { $0.name == "requires_confirmation" })
  }

  func testStorageDirectoriesOperationOnlyRegisteredFromBackendV3() throws {
    // `/storage/directories` 自 v3.0.0 起才有；给 v2 登记会在按版本做契约检查时误报接口缺失。
    let legacy = TVAPIContractCatalog.operations(backendVersion: "v2.15.6")
    XCTAssertFalse(legacy.contains { $0.operationID == "GET /storage/directories" })

    let modern = try XCTUnwrap(
      TVAPIContractCatalog.operations(backendVersion: "v3.0.0")
        .first { $0.operationID == "GET /storage/directories" })
    XCTAssertEqual(modern.method, "GET")
    XCTAssertEqual(modern.pathTemplate, "/storage/directories")
  }

  func testDownloadAddNestedSameNameFieldDoesNotInheritRootType() throws {
    let catalog = try downloadAddCatalog()
    let nestedDownloader = nullableSchema(type: "integer")
    let baseline = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(
            torrentProperties: torrentInProperties(titleType: "string", extra: [
              "downloader": nestedDownloader
            ])
          )
        ])
      ]
    )
    let unchanged = OpenAPIContractChecker.check(live: baseline, baseline: baseline, catalog: [catalog])
    XCTAssertFalse(
      unchanged.failures.contains { $0.path.contains("torrent_in") && $0.path.contains("downloader") },
      unchanged.formattedDescription
    )
    XCTAssertFalse(
      unchanged.reviews.contains { $0.path.contains("torrent_in") && $0.path.contains("downloader") },
      unchanged.formattedDescription
    )

    let live = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(
            torrentProperties: torrentInProperties(titleType: "string", extra: [
              "downloader": nullableSchema(type: "string")
            ])
          )
        ])
      ]
    )
    let changed = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: [catalog])
    XCTAssertTrue(
      changed.failures.contains {
        $0.operationID == "POST /download/add"
          && $0.kind == .bodyFieldTypeMismatch
          && $0.path.contains("torrent_in")
          && $0.path.contains("downloader")
      },
      changed.formattedDescription
    )
    XCTAssertFalse(
      changed.failures.contains {
        $0.path == "body.downloader" || $0.path.hasSuffix(".downloader") && !$0.path.contains("torrent_in")
      },
      changed.formattedDescription
    )
  }

  func testDownloadAddUncataloguedRootOptionalFieldChangeIsNotFailure() throws {
    let catalog = try downloadAddCatalog()
    XCTAssertFalse(catalog.bodyFields.contains { $0.name == "music_type" })
    let baseline = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(
            torrentProperties: torrentInProperties(titleType: "string"),
            extraRoot: ["music_type": nullableSchema(type: "string")]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(
            torrentProperties: torrentInProperties(titleType: "string"),
            extraRoot: ["music_type": nullableSchema(type: "integer")]
          )
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: [catalog])
    XCTAssertFalse(
      report.failures.contains { $0.path.contains("music_type") },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.reviews.contains { $0.path.contains("music_type") },
      report.formattedDescription
    )
  }

  func testDownloadAddNestedNewRequiredFieldIsFailure() throws {
    let catalog = try downloadAddCatalog()
    let properties = torrentInProperties(titleType: "string")
    let baseline = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(torrentProperties: properties, torrentRequired: [])
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/download/add": .object([
          "post": downloadAddOperation(torrentProperties: properties, torrentRequired: ["title"])
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(live: live, baseline: baseline, catalog: [catalog])
    XCTAssertTrue(
      report.failures.contains {
        $0.operationID == "POST /download/add"
          && $0.kind == .missingRequiredBodyField
          && $0.path.contains("torrent_in")
          && $0.path.contains("title")
      },
      report.formattedDescription
    )
  }

  func testAnyOfBranchReorderIsNotBlocking() throws {
    try assertUnionReorderIsNotBlocking(combinator: "anyOf")
  }

  func testOneOfBranchReorderIsNotBlocking() throws {
    try assertUnionReorderIsNotBlocking(combinator: "oneOf")
  }

  func testUnionReorderDoesNotHideNestedChange() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "anyOf",
            branches: [
              profileBranch(idType: "integer"),
              profileBranch(idType: "string"),
            ]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "anyOf",
            branches: [
              profileBranch(idType: "boolean"),
              profileBranch(idType: "integer"),
            ]
          )
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: [sampleResultCatalog()]
    )
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .responseFieldTypeMismatch && $0.path.contains("id")
      },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.failures.contains { $0.kind == .unverifiedSchema },
      report.formattedDescription
    )
  }

  func testUnionBranchCountChangeIsUnverified() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "anyOf",
            branches: [
              profileBranch(idType: "integer"),
              profileBranch(idType: "string"),
            ]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "anyOf",
            branches: [
              profileBranch(idType: "integer"),
              profileBranch(idType: "string"),
              profileBranch(idType: "boolean"),
            ]
          )
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: [sampleResultCatalog()]
    )
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .unverifiedSchema
          && $0.operationID == "GET /sample"
          && $0.path.contains("result")
      },
      report.formattedDescription
    )
  }

  func testUnionDescriptionAndKeyOrderDoNotAffectBranchIdentity() throws {
    let baseline = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "oneOf",
            branches: [
              profileBranch(idType: "integer", description: "int profile", extraFirst: false),
              profileBranch(idType: "string", description: "string profile", extraFirst: false),
            ]
          )
        ])
      ]
    )
    let live = try makeDocument(
      paths: [
        "/api/v1/sample": .object([
          "get": unionResultGET(
            combinator: "oneOf",
            branches: [
              profileBranch(idType: "string", description: "renamed string", extraFirst: true),
              profileBranch(idType: "integer", description: "renamed int", extraFirst: true),
            ]
          )
        ])
      ]
    )
    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: [sampleResultCatalog()]
    )
    XCTAssertTrue(
      report.failures.filter { $0.operationID == "GET /sample" }.isEmpty,
      report.formattedDescription
    )
    XCTAssertTrue(
      report.reviews.filter { $0.operationID == "GET /sample" }.isEmpty,
      report.formattedDescription
    )
  }

  func testAnyOfVersusOneOfSameBranchesIsUnverified() throws {
    let branches = [
      profileBranch(idType: "integer"),
      profileBranch(idType: "string"),
    ]
    let baseline = try makeDocument(
      paths: ["/api/v1/sample": .object(["get": unionResultGET(combinator: "anyOf", branches: branches)])]
    )
    let live = try makeDocument(
      paths: ["/api/v1/sample": .object(["get": unionResultGET(combinator: "oneOf", branches: branches)])]
    )
    let report = OpenAPIContractChecker.check(
      live: live,
      baseline: baseline,
      catalog: [sampleResultCatalog()]
    )
    XCTAssertTrue(
      report.failures.contains {
        $0.kind == .unverifiedSchema && $0.path.contains("result")
      },
      report.formattedDescription
    )
  }

  func testRecursiveRequestArrayItemAgainstItselfIsNotNarrowing() throws {
    let fileItem = JSONValue.object([
      "type": .string("object"),
      "properties": .object([
        "name": .object(["type": .string("string")]),
        "children": .object([
          "anyOf": .array([
            .object([
              "type": .string("array"),
              "items": .object(["$ref": .string("#/components/schemas/FileItem")]),
            ]),
            .object(["type": .string("null")]),
          ])
        ]),
      ]),
    ])
    let document = try makeDocument(
      paths: [
        "/api/v1/transfer/manual": .object([
          "post": bodyOperation(
            properties: [
              "fileitem": .object(["$ref": .string("#/components/schemas/FileItem")]),
              "transfer_type": .object(["type": .string("string")]),
            ]
          )
        ])
      ],
      schemas: ["FileItem": fileItem]
    )
    let catalog = [
      TVAPIOperationBuilder.mutation(
        "POST",
        "/transfer/manual",
        body: [
          TVAPIFields.field("fileitem", .object),
          TVAPIFields.field("transfer_type", .string, alwaysSent: true),
        ],
        coverage: [.urlProtocol]
      )
    ]
    let report = OpenAPIContractChecker.check(live: document, baseline: document, catalog: catalog)
    XCTAssertFalse(
      report.failures.contains { $0.path.contains("children") || $0.kind == .bodyFieldTypeMismatch },
      report.formattedDescription
    )
    XCTAssertFalse(
      report.reviews.contains { $0.path.contains("children") || $0.kind == .bodyFieldTypeMismatch },
      report.formattedDescription
    )
  }

  func testMediaFavoritesStartAtV340OnBothEditions() {
    let favorites: Set<String> = [
      "GET /mediaserver/favorites", "GET /mediaserver/favorites/status", "POST /mediaserver/favorite",
    ]
    for edition in [MoviePilotEdition.standard, .lite] {
      let before = TVAPIContractCatalog.operations(backendVersion: "v3.3.10", edition: edition)
      let after = TVAPIContractCatalog.operations(backendVersion: "v3.4.0", edition: edition)
      XCTAssertTrue(favorites.isDisjoint(with: before.map(\.operationID)))
      XCTAssertTrue(favorites.isSubset(of: after.map(\.operationID)))
    }
  }

  func testLiteUsesItsOwnBaselineAndExcludesStandardOnlyOperationsAndPlayServer() throws {
    let baseline = try OpenAPIContractSupport.loadDocument("openapi-lite-baseline.json")
    XCTAssertEqual(baseline.version, BackendCompatibilityRegistry.lite.latestVersion.description)
    let lite = TVAPIContractCatalog.operations(backendVersion: baseline.version, edition: .lite)
    let standard = TVAPIContractCatalog.operations(backendVersion: baseline.version)
    let removed = Set(standard.map(\.operationID)).subtracting(lite.map(\.operationID))
    XCTAssertEqual(removed, [
      "POST /history/transfer/{history_id}/ai-redo", "POST /history/transfer/ai-redo", "POST /storage/agent/list",
    ])
    XCTAssertEqual(lite.count, standard.count - removed.count)
    let play = try XCTUnwrap(lite.first { $0.pathTemplate == "/mediaserver/play/{itemid}" })
    XCTAssertEqual(play.parameters.map(\.name), ["itemid"])
    let report = OpenAPIContractChecker.check(
      live: baseline, baseline: baseline, catalog: lite, exceptions: try OpenAPIContractSupport.loadExceptions())
    XCTAssertFalse(report.hasBlockingFindings, report.formattedDescription)
  }

  func testUnchangedCommittedBaselineHasNoBlockingFindings() throws {
    let baseline = try OpenAPIContractSupport.loadDocument("openapi-baseline.json")
    let exceptions = try OpenAPIContractSupport.loadExceptions()
    let report = OpenAPIContractChecker.check(
      live: baseline,
      baseline: baseline,
      catalog: TVAPIContractCatalog.operations(backendVersion: baseline.version),
      exceptions: exceptions
    )
    XCTAssertTrue(
      report.failures.isEmpty,
      report.formattedDescription
    )
    XCTAssertTrue(
      report.reviews.isEmpty,
      report.formattedDescription
    )
  }

  func testManualPagingContractRejectsMissingOrMistypedParameters() throws {
    let catalog = TVAPIContractCatalog.operations(backendVersion: "v3.1.2-1")
      .filter(isTorrentResourceStream)
    let valid = try pagingDocument()
    let validReport = OpenAPIContractChecker.check(live: valid, baseline: nil, catalog: catalog)
    XCTAssertTrue(validReport.failures.isEmpty, validReport.formattedDescription)
    XCTAssertEqual(catalog.count, 2)

    for parameter in ["manual_paging", "page", "source"] {
      let missing = try pagingDocument(omitting: parameter)
      let missingReport = OpenAPIContractChecker.check(live: missing, baseline: nil, catalog: catalog)
      XCTAssertEqual(Set(missingReport.failures.filter { $0.kind == .undeclaredParameter }.map(\.operationID)),
        Set(catalog.map(\.operationID)), missingReport.formattedDescription)

      let mistyped = try pagingDocument(mistyping: parameter)
      let typeReport = OpenAPIContractChecker.check(live: mistyped, baseline: nil, catalog: catalog)
      XCTAssertEqual(Set(typeReport.failures.filter { $0.kind == .parameterTypeMismatch }.map(\.operationID)),
        Set(catalog.map(\.operationID)), typeReport.formattedDescription)
    }
  }

  private func pagingDocument(omitting: String? = nil, mistyping: String? = nil) throws -> OpenAPIDocument {
    // 官方 v3.1.2 的两个 SSE 端点增加这些参数；TV 从 v3.1.2-1 开始使用。
    var paths: [String: JSONValue] = [:]
    for media in [false, true] {
      let names = media
        ? ["media_id", "media_source", "mtype", "area", "title", "year", "season", "sites"]
        : ["keyword", "sites"]
      let parameters: [JSONValue] = (names + ["manual_paging", "page", "source"])
        .filter { $0 != omitting }.map { name in
          let type = name == "manual_paging" ? "boolean" : (["page", "season"].contains(name) ? "integer" : "string")
          return .object([
            "name": .string(name), "in": .string(name == "media_id" ? "path" : "query"),
            "required": .bool(name == "media_id" || name == "media_source"),
            "schema": .object(["type": .string(name == mistyping ? "array" : type)]),
          ])
        }
      paths[media ? "/api/v1/search/media/{media_id}/stream" : "/api/v1/search/title/stream"] = .object([
        "get": .object([
          "parameters": .array(parameters),
          "responses": .object(["200": .object(["content": .object([
            "text/event-stream": .object(["schema": .object(["type": .string("string")])])
          ])])]),
        ])
      ])
    }
    return try makeDocument(paths: paths)
  }
}

private func isTorrentResourceStream(_ operation: TVAPIOperation) -> Bool {
  operation.pathTemplate == "/search/title/stream"
    || operation.pathTemplate == "/search/media/{media_id}/stream"
}

@MainActor
final class OpenAPIContractCatalogIntegrityTests: XCTestCase {
  func testWidgetContextRequiresOwnerFromVersion320() {
    let cases: [(String?, Bool)] = [
      (nil, false), ("unknown", false), ("v3.1.9", false), ("v3.2.0", true), ("v3.3.5", true),
    ]
    for (version, supported) in cases {
      let context = TVAPIContractCatalog.operations(backendVersion: version).filter {
        $0.pathTemplate == "/widget/context"
      }
      XCTAssertEqual(context.count, supported ? 1 : 0, version ?? "nil")
      for operation in context {
        XCTAssertEqual(operation.method, "GET")
        XCTAssertEqual(operation.responseKind, .moviePilotEnvelope)
        XCTAssertEqual(operation.requiredResponseFields, [TVAPIFields.field("owner", .string, required: true)])
      }
    }
  }

  func testManualPagingCatalogMatchesProductionVersionGate() {
    for version: String? in [nil, "unknown", "v3.0.8", "v3.1.2", "v3.1.2-1", "v3.1.4", "v3.1.5", "v3.1.6", "v3.1.7", "v3.1.8", "v3.1.9"] {
      let search = TVAPIContractCatalog.operations(backendVersion: version)
        .filter(isTorrentResourceStream)
      for operation in search {
        XCTAssertEqual(operation.parameters.contains { $0.name == "manual_paging" },
          ResourceSearchQuery.supportsPaging(backendVersion: BackendVersion(version)))
      }
    }
  }

  /// 豆瓣短评/影评只在 TV 实际会调用的后端版本（v3.2.1 起）登记；更低、缺失或读不出的版本
  /// TV 不调用，登记了会把「未登记后端版本」误报成已调用端点。
  func testDoubanDiscussionCatalogFollowsVersionGate() {
    let expectations: [(String?, Bool)] = [
      (nil, false), ("unknown", false), ("v3.0.8", false), ("v3.1.7", false), ("v3.2.0", false),
      ("v3.2.1", true), ("v3.2.1-1", true), ("v3.2.3", true), ("v3.3.0", true),
    ]
    for (version, registered) in expectations {
      let discussion = TVAPIContractCatalog.operations(backendVersion: version).filter {
        $0.pathTemplate == "/douban/interests/{doubanid}/{type_name}"
          || $0.pathTemplate == "/douban/reviews/{doubanid}/{type_name}"
      }
      XCTAssertEqual(discussion.count, registered ? 2 : 0, version ?? "nil")
      for operation in discussion {
        XCTAssertEqual(
          Set(operation.parameters.filter { $0.location == .query }.map(\.name)),
          ["start", "count"],
          version ?? "nil"
        )
      }
    }
  }

  func testMediaMappingMatchCatalogFollowsVersionGate() {
    let expectations: [(String?, Bool, Int)] = [
      (nil, false, 0), ("unknown", false, 0), ("v3.2.6", false, 0), ("v3.2.8", false, 1),
      ("v3.2.9", true, 2), ("v3.2.9-1", true, 2), ("v3.3.0", true, 2),
    ]
    for (version, registered, expectedMappingCount) in expectations {
      let mapping = TVAPIContractCatalog.operations(backendVersion: version).filter {
        $0.pathTemplate == "/media/mapping" || $0.pathTemplate == "/media/mapping/match"
      }
      XCTAssertEqual(mapping.count, expectedMappingCount, version ?? "nil")
      let match = mapping.filter { $0.pathTemplate == "/media/mapping/match" }
      XCTAssertEqual(match.count, registered ? 1 : 0, version ?? "nil")
      for operation in match {
        XCTAssertEqual(operation.method, "POST")
        XCTAssertEqual(
          Set(operation.bodyFields.filter(\.required).map(\.name)),
          ["media_source", "media_id", "type"]
        )
        XCTAssertEqual(
          operation.bodyFields.first { $0.name == "season" }?.required,
          false
        )
      }
    }
  }

  func testSubtitleStreamsNeverUseTorrentPagingParameters() {
    for version: String? in [nil, "unknown", "v3.0.8", "v3.1.2-1", "v3.1.5"] {
      let streams = TVAPIContractCatalog.operations(backendVersion: version).filter {
        $0.pathTemplate == "/search/subtitle/title/stream"
          || $0.pathTemplate == "/search/subtitle/media/{media_id}/stream"
      }
      XCTAssertEqual(streams.count, 2, version ?? "nil")
      for operation in streams {
        XCTAssertFalse(operation.parameters.contains { $0.name == "manual_paging" || $0.name == "source" })
        XCTAssertFalse(operation.parameters.contains { $0.name == "page" || $0.name == "title" || $0.name == "year" })
      }
    }
  }

  func testLibraryIndexStartsAt336AndHistoryIncludesStatus() throws {
    for version in [nil, "dev", "v3.3.5", "v3.3.6", "v3.3.6-1", "v3.4.1"] {
      let operations = TVAPIContractCatalog.operations(backendVersion: version)
      let index = operations.first { $0.operationID == "GET /mediaserver/browse/index" }
      XCTAssertEqual(index != nil, ["v3.3.6", "v3.3.6-1", "v3.4.1"].contains(version ?? ""))
      let history = try XCTUnwrap(operations.first { $0.operationID == "GET /history/transfer" })
      XCTAssertTrue(history.parameters.contains { $0.name == "status" && $0.location == .query })
    }
  }

  func testPlaybackCatalogFollowsTVReadGatesAndBindingFields() {
    let bindings = "GET /mediaserver/account-bindings"
    let clients = "GET /mediaserver/clients"
    let cases: [(String?, [String])] = [
      (nil, []), ("dev", []), ("v3.2.15", []), ("v3.2.16", [bindings]), ("v3.3.0", [bindings]),
      ("v3.3.1", [bindings]), ("v3.3.2", [bindings, clients]), ("v3.3.7", [bindings, clients]),
    ]
    for (version, expected) in cases {
      let entries = TVAPIContractCatalog.operations(backendVersion: version).filter {
        $0.operationID == bindings || $0.operationID == clients
      }
      XCTAssertEqual(Set(entries.map(\.operationID)), Set(expected), version ?? "nil")
      for entry in entries {
        XCTAssertTrue(entry.parameters.isEmpty)
        XCTAssertEqual(entry.responseKind, .moviePilotEnvelope)
        if entry.operationID == bindings {
          XCTAssertEqual(Set(entry.requiredResponseFields.map(\.name)), ["server", "server_type", "status"])
          XCTAssertEqual(entry.dependedResponseFields, [
            TVAPIFields.field("remote_username", .string), TVAPIFields.field("updated_at", .integer),
          ])
        } else {
          XCTAssertEqual(Set(entry.dependedResponseFields.map(\.name)), ["name", "type"])
        }
      }
    }
  }

  func testEpisodeMapContractChecksVersionParametersAndStringValues() throws {
    let path = "/mediaserver/episodes/{itemid}/{season}"
    for edition in [MoviePilotEdition.standard, .lite] {
      for version in ["v3.2.15", "v3.2.16", "v3.3.2", "v3.4.0"] {
        let matches = TVAPIContractCatalog.operations(backendVersion: version, edition: edition)
          .filter { $0.operationID == "GET " + path }
        if version == "v3.2.15" { XCTAssertTrue(matches.isEmpty); continue }
        XCTAssertEqual(matches.count, 1)
        let map = try XCTUnwrap(matches.first)
        XCTAssertEqual(map.parameters, [TVAPIParam.path("itemid"), TVAPIParam.path("season", type: .integer),
          TVAPIParam.query("server", alwaysSent: true)])
        XCTAssertEqual(map.dictionaryValueType, .string)
      }
    }

    let map = try XCTUnwrap(TVAPIContractCatalog.operations(backendVersion: "v3.2.16").first { $0.pathTemplate == path })
    func report(_ value: String) throws -> OpenAPIContractReport {
      let params = map.parameters.map { field in
        JSONValue.object(["name": .string(field.name), "in": .string(field.location.rawValue),
          "required": .bool(field.location == .path), "schema": .object(["type": .string(field.jsonType.rawValue)])])
      }
      let dictionary = JSONValue.object(["type": .string("object"), "additionalProperties": .object(["type": .string(value)])])
      let document = try makeDocument(paths: [
        "/api/v1" + path: .object(["get": .object(["parameters": .array(params),
          "responses": successResponse(schema: .object(["type": .string("object"), "properties": .object(["data": dictionary])]))])])
      ])
      return OpenAPIContractChecker.check(live: document, baseline: nil, catalog: [map])
    }
    let valid = try report("string")
    XCTAssertTrue(valid.failures.isEmpty, valid.formattedDescription)
    XCTAssertTrue(try report("integer").failures.contains { $0.kind == .responseStructureChanged })
  }

  func testManualMarksPrecedeStreamingProgressReports() throws {
    let writes = ["POST /mediaserver/progress", "POST /mediaserver/played"]
    let reads = ["GET /mediaserver/seasons", "GET /mediaserver/season-episodes", "GET /mediaserver/detail"]
    let early = TVAPIContractCatalog.operations(backendVersion: "v3.2.16").map(\.operationID)
    XCTAssertTrue(Set(reads).isSubset(of: early))
    for version in [nil, "dev", "v3.2.15", "v3.2.16", "v3.3.1", "v3.3.2", "v3.3.7"] {
      let entries = TVAPIContractCatalog.operations(backendVersion: version).filter { writes.contains($0.operationID) }
      guard version == "v3.3.2" || version == "v3.3.7" else {
        let expected = version == "v3.2.16" || version == "v3.3.1" ? [writes[1]] : []
        XCTAssertEqual(entries.map(\.operationID), expected, version ?? "nil")
        continue
      }
      XCTAssertEqual(Set(entries.map(\.operationID)), Set(writes))
      let progress = try XCTUnwrap(entries.first { $0.operationID == writes[0] })
      XCTAssertEqual(Set(progress.dependedResponseFields.map(\.name)), ["reported", "needs_account_bind", "play_session_id"])
      XCTAssertFalse(progress.bodyFields.contains { $0.name == "platform" })
      let played = try XCTUnwrap(entries.first { $0.operationID == writes[1] })
      XCTAssertEqual(Set(played.bodyFields.map(\.name)), ["server", "item_id", "played"])
    }
  }

  func testProductionAPIPathsAreRegisteredInCatalog() {
    let gaps = TVAPIContractSourceScanner.coverageGaps()
    XCTAssertTrue(
      gaps.filter { $0.kind == .sourceUnregistered }.isEmpty,
      gaps.map { "\($0.operationID): \($0.message)" }.joined(separator: "\n")
    )
  }

  func testTaskSettingsAndTransferTargetCatalogTracksVersionAndEncodedFields() throws {
    let patch = "PATCH /download/{hashString}"
    let classify = "POST /download/{hashString}/classify-source"
    let target = "POST /transfer/manual/target-path"
    for (version, hasTarget, hasTasks) in [
      ("v2.13.1", false, false), ("v2.13.2", true, false), ("v2.15.6", true, false), ("v3.0.0", true, true),
    ] {
      let ids = Set(TVAPIContractCatalog.operations(backendVersion: version).map(\.operationID))
      XCTAssertEqual(ids.contains(target), hasTarget, version)
      XCTAssertEqual(ids.contains(patch), hasTasks, version)
      XCTAssertEqual(ids.contains(classify), hasTasks, version)
      XCTAssertTrue(ids.contains("DELETE /download/{hashString}"), version)
    }
    func check(_ id: String, _ request: some Encodable, required: Set<String>) throws {
      let op = try XCTUnwrap(TVAPIContractCatalog.operations.first { $0.operationID == id })
      let data = try JSONEncoder().encode(request)
      let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual(Set(object.keys), Set(op.bodyFields.map(\.name)), id)
      XCTAssertEqual(Set(op.requiredResponseFields.map(\.name)), required, id)
    }
    try check(target, TransferTargetQuery(logids: [12], target_storage: "local"), required: [])
    try check(patch, DownloadTaskPatch(
      downloader: "qb", tags: ["test"], trackers: ["tracker"], save_path: "/tv", category: "tv",
      download_limit: 2, upload_limit: 1, ratio_limit: 1.5, seeding_time_limit: 60
    ), required: ["hash", "downloader", "results"])
    let preview = DownloadClassification(
      hash: "hash", downloader: "qb", title: "剧", category: "tv", current_save_path: "/a", target_save_path: "/b",
      current_content_path: "/a/old", current_root_name: "old", proposed_root_name: "new", rename_required: true,
      changed: true, executed: false, relocated: false, renamed: false)
    try check(classify, DownloadClassificationRequest(client: "qb", category: "tv", rename: true, preview: preview),
      required: ["hash", "downloader", "current_save_path", "target_save_path", "rename_required",
        "changed", "executed", "relocated", "renamed"])
  }

  func testContractSourceScannerReportsSplitFilesAndUnreadableSources() throws {
    // 正向对照，走真正的扫描入口：只有“无 gap”断言时，扫描漏掉拆出的文件或读不到源码都会静默通过。
    // 临时仓库里，子目录中的扩展文件带一条未登记路径，固定扫描列表里的 RecommendViewModel 故意缺失。
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory.appendingPathComponent("contract-scan-\(UUID().uuidString)")
    defer { try? fileManager.removeItem(at: root) }
    let services = root.appendingPathComponent("MoviePilot-TV/Services")
    let viewModels = root.appendingPathComponent("MoviePilot-TV/ViewModels")
    for directory in [
      root.appendingPathComponent("MoviePilot-TV.xcodeproj"), services.appendingPathComponent("Probe"), viewModels,
    ] {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try Data(#"let path = "/media/unregistered_probe""#.utf8).write(to: services.appendingPathComponent("APIService.swift"))
    try Data(#"""
      let path = "/contract-scan-probe/split-file/unregistered"
      bearerRequest(endpoint: "/download/\(target.hash)", semantics: .mutation(method: "PUT"))
      bearerRequest(endpoint: "/download/\(target.hash)", semantics: .mutation(method: "PATCH"))
      """#.utf8)
      .write(to: services.appendingPathComponent("Probe/APIService+Probe.swift"))
    try Data().write(to: viewModels.appendingPathComponent("ExploreViewModel.swift"))

    let gaps = TVAPIContractSourceScanner.coverageGaps(
      from: root.appendingPathComponent("MoviePilot-TV-Tests/OpenAPI/Probe.swift").path)
    let ids = gaps.filter { $0.kind == .sourceUnregistered }.map(\.operationID)
    XCTAssertTrue(ids.contains("/media/unregistered_probe"), "静态路径不能由动态媒体详情路径顶替")
    XCTAssertTrue(ids.contains("/contract-scan-probe/split-file/unregistered"), "拆出的扩展文件没有被扫描：\(ids)")
    XCTAssertTrue(ids.contains(#"PUT /download/\(target.hash)"#), "同路径的其他操作不能代替 PUT")
    XCTAssertFalse(ids.contains(#"PATCH /download/\(target.hash)"#))
    XCTAssertTrue(ids.contains { $0.hasSuffix("MoviePilot-TV/ViewModels/RecommendViewModel.swift") }, "读不到的源码要报缺口：\(ids)")
    XCTAssertFalse(ids.contains { $0.hasSuffix("ExploreViewModel.swift") }, "读得到的文件不该报缺口：\(ids)")
  }

  @MainActor
  func testManualTransferCatalogIncludesEncodedTransferType() throws {
    let form = ReorganizeForm(
      fileitem: FileItem(name: "movie.mkv", path: "/downloads/movie.mkv", type: "file", size: 1),
      fileitems: nil,
      logid: 7,
      target_storage: "local",
      transfer_type: "copy",
      target_path: "/media",
      min_filesize: 0,
      scrape: false,
      from_history: false
    )
    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(form))
    let encoded = try XCTUnwrap(object as? [String: Any])
    let catalog = try XCTUnwrap(
      TVAPIContractCatalog.operations.first { $0.operationID == "POST /transfer/manual" }
    )
    let names = Set(catalog.bodyFields.map(\.name))
    XCTAssertTrue(names.contains("transfer_type"))
    let missing = encoded.keys.filter { !names.contains($0) }.sorted()
    XCTAssertTrue(missing.isEmpty, "实际编码的请求字段未登记：\(missing.joined(separator: ", "))")
    XCTAssertEqual(encoded["transfer_type"] as? String, "copy")
  }
}

private func makeDocument(
  paths: [String: JSONValue],
  schemas: [String: JSONValue] = [:]
) throws -> OpenAPIDocument {
  try OpenAPIDocument.parse(
    root: .object([
      "openapi": .string("3.1.0"),
      "info": .object([
        "title": .string("MoviePilot"),
        "version": .string("v3.0.4"),
      ]),
      "paths": .object(paths),
      "components": .object(["schemas": .object(schemas)]),
    ])
  )
}

private func simpleGET() -> JSONValue {
  .object([
    "responses": successResponse(schema: .object(["type": .string("object")]))
  ])
}

private func bodyOperation(
  properties: [String: JSONValue],
  required: [String] = [],
  responseProperties: [String: JSONValue] = [:]
) -> JSONValue {
  .object([
    "requestBody": .object([
      "required": .bool(true),
      "content": .object([
        "application/json": .object([
          "schema": .object([
            "type": .string("object"),
            "required": .array(required.map { .string($0) }),
            "properties": .object(properties),
          ])
        ])
      ]),
    ]),
    "responses": successResponse(
      schema: .object([
        "type": .string("object"),
        "properties": .object(responseProperties),
      ])
    ),
  ])
}

private func arrayGET(
  itemProperties: [String: JSONValue],
  required: [String]
) -> JSONValue {
  .object([
    "responses": successResponse(
      schema: .object([
        "type": .string("array"),
        "items": .object([
          "type": .string("object"),
          "required": .array(required.map { .string($0) }),
          "properties": .object(itemProperties),
        ]),
      ])
    )
  ])
}

private func objectGET(
  properties: [String: JSONValue],
  required: [String]
) -> JSONValue {
  .object([
    "responses": successResponse(
      schema: .object([
        "type": .string("object"),
        "required": .array(required.map { .string($0) }),
        "properties": .object(properties),
      ])
    )
  ])
}

private func tokenLoginOperation(
  tokenProperties: [String: JSONValue],
  required: [String]
) -> JSONValue {
  .object([
    "requestBody": .object([
      "required": .bool(true),
      "content": .object([
        "application/x-www-form-urlencoded": .object([
          "schema": .object([
            "type": .string("object"),
            "required": .array([.string("username"), .string("password")]),
            "properties": .object([
              "username": .object(["type": .string("string")]),
              "password": .object(["type": .string("string")]),
            ]),
          ])
        ])
      ]),
    ]),
    "responses": successResponse(
      schema: .object([
        "type": .string("object"),
        "required": .array(required.map { .string($0) }),
        "properties": .object(tokenProperties),
      ])
    ),
  ])
}

private func successResponse(schema: JSONValue) -> JSONValue {
  .object([
    "200": .object([
      "content": .object([
        "application/json": .object([
          "schema": schema
        ])
      ])
    ])
  ])
}

private func downloadAddCatalog() throws -> TVAPIOperation {
  try XCTUnwrap(
    TVAPIContractCatalog.operations.first { $0.operationID == "POST /download/add" }
  )
}

private func sampleResultCatalog() -> TVAPIOperation {
  TVAPIOperationBuilder.get(
    "/sample",
    dependedResponse: [TVAPIFields.field("result", .object)],
    coverage: [.liveReadOnly]
  )
}

private func nullableSchema(type: String) -> JSONValue {
  .object([
    "anyOf": .array([
      .object(["type": .string(type)]),
      .object(["type": .string("null")]),
    ])
  ])
}

private func torrentInProperties(
  titleType: String,
  extra: [String: JSONValue] = [:]
) -> [String: JSONValue] {
  var properties: [String: JSONValue] = [
    "site": nullableSchema(type: "string"),
    "title": nullableSchema(type: titleType),
    "enclosure": nullableSchema(type: "string"),
  ]
  for (name, schema) in extra {
    properties[name] = schema
  }
  return properties
}

private func downloadAddOperation(
  torrentProperties: [String: JSONValue],
  extraRoot: [String: JSONValue] = [:],
  torrentRequired: [String] = [],
  rootRequired: [String] = ["torrent_in"]
) -> JSONValue {
  var properties: [String: JSONValue] = [
    "torrent_in": .object([
      "type": .string("object"),
      "required": .array(torrentRequired.map { .string($0) }),
      "properties": .object(torrentProperties),
    ]),
    "downloader": nullableSchema(type: "string"),
    "save_path": nullableSchema(type: "string"),
    "allow_unrecognized": nullableSchema(type: "boolean"),
  ]
  for (name, schema) in extraRoot {
    properties[name] = schema
  }
  return bodyOperation(
    properties: properties,
    required: rootRequired,
    responseProperties: ["requires_confirmation": nullableSchema(type: "boolean")]
  )
}

private func unionResultGET(combinator: String, branches: [JSONValue]) -> JSONValue {
  objectGET(
    properties: [
      "result": .object([
        combinator: .array(branches)
      ])
    ],
    required: []
  )
}

private func profileBranch(
  idType: String,
  description: String? = nil,
  extraFirst: Bool = false
) -> JSONValue {
  let idSchema: JSONValue = .object(["type": .string(idType)])
  let nameSchema: JSONValue = .object(["type": .string("string")])
  let profileProperties: [String: JSONValue]
  if extraFirst {
    profileProperties = ["name": nameSchema, "id": idSchema]
  } else {
    profileProperties = ["id": idSchema, "name": nameSchema]
  }
  var object: [String: JSONValue] = [
    "type": .string("object"),
    "properties": .object([
      "profile": .object([
        "type": .string("object"),
        "properties": .object(profileProperties),
      ])
    ]),
  ]
  if let description {
    object["description"] = .string(description)
  }
  return .object(object)
}

private func assertUnionReorderIsNotBlocking(
  combinator: String,
  file: StaticString = #filePath,
  line: UInt = #line
) throws {
  let baseline = try makeDocument(
    paths: [
      "/api/v1/sample": .object([
        "get": unionResultGET(
          combinator: combinator,
          branches: [
            profileBranch(idType: "integer"),
            profileBranch(idType: "string"),
          ]
        )
      ])
    ]
  )
  let live = try makeDocument(
    paths: [
      "/api/v1/sample": .object([
        "get": unionResultGET(
          combinator: combinator,
          branches: [
            profileBranch(idType: "string"),
            profileBranch(idType: "integer"),
          ]
        )
      ])
    ]
  )
  let report = OpenAPIContractChecker.check(
    live: live,
    baseline: baseline,
    catalog: [sampleResultCatalog()]
  )
  XCTAssertTrue(
    report.failures.filter { $0.operationID == "GET /sample" }.isEmpty,
    report.formattedDescription,
    file: file,
    line: line
  )
  XCTAssertTrue(
    report.reviews.filter { $0.operationID == "GET /sample" }.isEmpty,
    report.formattedDescription,
    file: file,
    line: line
  )
}
